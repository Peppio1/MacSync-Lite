import SwiftUI
import AppKit
import MacSyncLiteCore
import UniformTypeIdentifiers

private struct Settings: Codable, Equatable {
    var pairs:[MirrorPair]=[]
    var mirror=true
    var rectify=true
    // v0.1.1 disabled both by default and reset mirror on configuration changes.
    var operationalDefaultsApplied:Bool?=true
    var mirrorProtection:LiteMirrorProtection?
    var auditEnabled=false
    var syncEnabled=false
    var audit=SyncSchedule(frequency:.weekly,interval:1,hour:9,minute:0,weekday:2)
    var sync=SyncSchedule.standard
    // Optional fields permit decoding the pre-redesign configuration.
    var calendarPlan:LiteCalendarPlan?
    // Persist the original calendar occurrence, including an early run.
    var coordinatedCycle:LiteCoordinatedCycle?
    var lastAutomaticSyncSlot:Date?
    var backgroundAtLogin:Bool?
    var reconnectSMB:Bool?
    var expectedDestinations:[String:DirectoryBinding]?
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
            guard !loadingState,settings != oldValue else{return}
            save()
            if settings.pairs != oldValue.pairs && !previewOnly {
                archive=LiteArchiveSummary(pairs:settings.pairs);saveArchive()
                sourceHealth=[:];destinationHealth=[:];lastProbe=nil
            }
            if settings.calendarPlan != oldValue.calendarPlan || settings.auditEnabled != oldValue.auditEnabled || settings.syncEnabled != oldValue.syncEnabled || settings.pairs != oldValue.pairs {
                // A waiting cycle cannot authorize a synchronization using
                // a snapshot from a different configuration. Do not discard
                // durable state while loading settings at startup.
                if ready,settings.coordinatedCycle?.terminal==false {
                    settings.coordinatedCycle=nil
                    save()
                }
                refreshCalendar(now:Date())
            }
        }
    }
    @Published var status="Pronto. Configurare le cartelle e avviare Scansione destinazione."
    @Published var progress:LiteProgress?
    @Published var operationStarted:Date?
    @Published var archive=LiteArchiveSummary()
    @Published var busy=false
    @Published var lastAudit:Date?
    @Published var lastSync:Date?
    @Published var nextAudit:Date?
    @Published var nextSync:Date?
    @Published var result:MirrorResult?
    @Published var lastCycle:LiteCycleRecord?
    @Published var records:[LiteCycleRecord]=[]
    @Published var paused=false
    @Published var previewOnly=false
    @Published var sourceHealth:[UUID:FolderHealth]=[:]
    @Published var destinationHealth:[UUID:FolderHealth]=[:]
    @Published var connecting=false
    private var lastProbe:Date?
    @Published private(set) var probeInFlight=false
    private var quitPending=false
    private var rebindInFlight=false
    private var startupHandled=false
    static weak var current:Model?
    private var lastAuditAttempt:Date?
    private let automaticAuditKinds=["Verifica archivio","Scansioni archivio","Scansione destinazione automatica"]
    var coordinatedSyncLabel:String? {
        guard settings.auditEnabled,settings.syncEnabled,plan.coordinatesSameDay,settings.pairs.contains(where:{$0.isComplete}) else{return nil}
        if let cycle=settings.coordinatedCycle,!cycle.terminal {
            return cycle.phase == .awaitingSync ? "Dopo verifica connessioni":"Dopo scansione destinazione"
        }
        guard let audit=nextAudit,
              let cycle=plan.coordinatedCycle(auditDue:audit,consumed:settings.lastAutomaticSyncSlot),
              nextSync.map({$0 >= cycle.syncSlot}) ?? true else{return nil}
        return "Dopo scansione destinazione"
    }
    var nextOperationLabel:String {
        if let cycle=settings.coordinatedCycle,!cycle.terminal,coordinatedSyncLabel != nil {
            if cycle.phase == .awaitingSync {return "Sincronizzazione in attesa di connessioni"}
            if cycle.phase == .auditRunning {return "Sincronizzazione dopo scansione"}
            return "Scansione destinazione: "+liteDate(cycle.auditDue)
        }
        if coordinatedSyncLabel != nil {return "Scansione destinazione: "+liteDate(nextAudit)}
        return liteDate([nextAudit,nextSync].compactMap{$0}.min())
    }
    private var loadingState=true
    @Published var ready=false
    var canReset:Bool {!busy && !updateMode && !probeInFlight && !previewOnly && appLock != nil}
    @Published var updateMode=false
    private var updateSession:SignedUpdateSession?
    @Published var log:[String]=[]
    private let state=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("MacSync-Lite",isDirectory:true)
    private var appLock:ExclusiveArchiveLock?
    private var timer:Timer?
    private var cancel:Cancellation?
    init(previewOnly:Bool=false) {
        self.previewOnly=previewOnly
        if previewOnly {loadingState=false;ready=true;return}
        Self.current=self
        do {
            try FileManager.default.createDirectory(at:state,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            appLock=try ExclusiveArchiveLock(url:state.appendingPathComponent("application.lock"))
            let didReset=try LiteFactoryReset.completeIfScheduled(in:state)
            if didReset {status="Dati di MacSync-Lite azzerati. Configurare le cartelle e avviare Scansione destinazione."}
            let file=state.appendingPathComponent("settings.json")
            if FileManager.default.fileExists(atPath:file.path) {
                settings=try JSONDecoder().decode(Settings.self,from:Data(contentsOf:file))
                if settings.operationalDefaultsApplied != true {
                    settings.mirror=true;settings.rectify=true;settings.operationalDefaultsApplied=true
                }
            }
            ready=true
            if let data=try? Data(contentsOf:state.appendingPathComponent("archive-summary.json")),
               let stored=try? JSONDecoder().decode(LiteArchiveSummary.self,from:data),
               stored.pairs==settings.pairs {archive=stored}
            else {archive=LiteArchiveSummary(pairs:settings.pairs)}
            if let data=try? Data(contentsOf:state.appendingPathComponent("activity.json")),
               let history=try? JSONDecoder().decode([LiteCycleRecord].self,from:data) {
                records=history
                lastCycle=history.first{$0.kind == "Sincronizzazione"}
                lastSync=lastCycle?.finished
                lastAudit=history.first{automaticAuditKinds.contains($0.kind) && $0.level == "Completato"}?.finished
                let latestAudit=history.first{automaticAuditKinds.contains($0.kind)}
                lastAuditAttempt=latestAudit?.finished
            }
            loadingState=false
            if settings.calendarPlan == nil {
                // Do not silently convert old minute schedules into unattended daily writes.
                settings.syncEnabled=false
                settings.auditEnabled=false
                settings.calendarPlan=LiteCalendarPlan()
            }
            let now=Date()
            if var cycle=settings.coordinatedCycle {
                if settings.auditEnabled && settings.syncEnabled && plan.coordinatesSameDay {
                    // A previously missed automatic occurrence must not
                    // launch at login. Preserve only a genuinely future audit.
                    cycle.restoreAfterRestart(at:now)
                    var cfg=settings;cfg.coordinatedCycle=cycle
                    if cycle.terminal {cfg.lastAutomaticSyncSlot=max(cfg.lastAutomaticSyncSlot ?? cycle.syncSlot,cycle.syncSlot)}
                    settings=cfg
                } else {settings.coordinatedCycle=nil}
            }
            refreshCalendar(now:now)
            refreshHealth(force:true)
            timer=Timer.scheduledTimer(withTimeInterval:1,repeats:true){[weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch { loadingState=false;ready=false;status="Avvio non completato: "+error.localizedDescription }
    }
    var plan:LiteCalendarPlan { settings.calendarPlan ?? LiteCalendarPlan() }
    func changePlan(_ edit:(inout LiteCalendarPlan)->Void) {
        var value=plan
        edit(&value)
        settings.calendarPlan=value
    }
    private func refreshCalendar(now:Date) {
        nextAudit=settings.auditEnabled ? plan.nextAudit(after:now,last:lastAuditAttempt ?? lastAudit):nil
        nextSync=settings.syncEnabled ? plan.nextUnconsumedSync(after:now,consumed:settings.lastAutomaticSyncSlot):nil
        if let cycle=settings.coordinatedCycle,!cycle.terminal,
           settings.auditEnabled,settings.syncEnabled,plan.coordinatesSameDay,
           cycle.phase == .awaitingAudit || cycle.phase == .auditRunning {
            nextAudit=cycle.auditDue
        }
    }
    private func storeRecord(_ value:LiteCycleRecord) {
        records.insert(value,at:0)
        if records.count>1000 {records.removeLast(records.count-1000)}
        guard !previewOnly,appLock != nil else{return}
        do {try JSONEncoder().encode(records).write(to:state.appendingPathComponent("activity.json"),options:.atomic)}
        catch{status+=" — Registro attività non salvato: "+error.localizedDescription}
    }
    private func saveArchive(){
        guard !previewOnly,appLock != nil else{return}
        do {try JSONEncoder().encode(archive).write(to:state.appendingPathComponent("archive-summary.json"),options:.atomic)}
        catch{status+=" — Dati scansione non salvati: "+error.localizedDescription}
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
    func addPair(){
        guard ready,!busy,!updateMode else{return}
        settings.pairs.append(MirrorPair(source:"",destination:""))
    }
    func choose(_ id:UUID,source:Bool) {
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true
        panel.canChooseFiles=false
        panel.allowsMultipleSelection=false
        panel.canCreateDirectories=false
        guard panel.runModal() == .OK,let url=panel.url else{return}
        setFolder(id,source:source,url:url)
    }
    func setFolder(_ id:UUID,source:Bool,url:URL){
        guard ready,!busy,!updateMode,url.isFileURL,
              let i=settings.pairs.firstIndex(where:{$0.id==id}) else{return}
        // Validate folder type without enumerating its contents.
        var directory:ObjCBool=false
        guard FileManager.default.fileExists(atPath:url.path,isDirectory:&directory),directory.boolValue else {
            status="Selezionare una cartella disponibile.";return
        }
        let selectedPath=url.resolvingSymlinksInPath().path
        let current=settings.pairs[i]
        // A repeated selection must not detach the journal from its mapping.
        if selectedPath.utf8.elementsEqual((source ? current.source:current.destination).utf8) {
            status="Percorso già configurato. Per sostituire il volume rimuovere prima il percorso."
            return
        }
        // Capture the real destination identity while the selected volume is available.
        if !source {
            let path=url.resolvingSymlinksInPath().path
            guard let binding=try? DirectoryBinding.read(URL(fileURLWithPath:path)),
                  !binding.volume.isNetworkVolume || (binding.volume.fileSystem=="smbfs" && binding.volume.isStrongIdentity) else{
                status="Destinazione non identificabile.";return
            }
            if path.hasPrefix("/Volumes/"),!binding.volume.isNetworkVolume,binding.volume.mountPath=="/" {
                status="La condivisione non è montata.";return
            }
            var expected=settings.expectedDestinations ?? [:]
            expected[path]=binding;settings.expectedDestinations=expected
        }
        // Changing a root creates a new mapping, never silently reuses its snapshot.
        let old=settings.pairs[i]
        settings.pairs[i]=MirrorPair(source:source ? url.resolvingSymlinksInPath().path:old.source,
                                     destination:source ? old.destination:url.resolvingSymlinksInPath().path)
        // A new mapping gets a new ID and requires its own verified snapshot.
        status="Configurazione modificata. Eseguire una nuova scansione destinazione."
    }
    func clearFolder(_ id:UUID,source:Bool){
        guard ready,!busy,!updateMode,let i=settings.pairs.firstIndex(where:{$0.id==id}) else{return}
        let old=settings.pairs[i]
        settings.pairs[i]=MirrorPair(source:source ? "":old.source,destination:source ? old.destination:"")
        status="Percorso rimosso dalla configurazione. Nessun file eliminato."
    }
    func removePair(_ id:UUID){
        guard ready,!busy,!updateMode else{return}
        settings.pairs.removeAll{$0.id==id}
    }
    func resetApplicationData(){
        guard canReset else {
            status="Azzeramento non disponibile: attendere la fine delle operazioni o del controllo connessioni."
            return
        }
        do {
            // Recover saved paths even if initialization failed before decoding them.
            let settingsFile=state.appendingPathComponent("settings.json")
            var paths=settings.pairs.flatMap{[$0.source,$0.destination]}
            if FileManager.default.fileExists(atPath:settingsFile.path) {
                let saved=try JSONDecoder().decode(Settings.self,from:Data(contentsOf:settingsFile))
                paths+=saved.pairs.flatMap{[$0.source,$0.destination]}
            }
            try LiteFactoryReset.schedule(in:state,configuredPaths:paths)
            ready=false
            timer?.invalidate()
            // The helper waits for the application process to exit, so the
            // next instance obtains the real application lock before reset.
            // Positional arguments avoid shell interpolation of the app path.
            if Bundle.main.bundleURL.pathExtension.lowercased()=="app" {
                let helper=Process()
                helper.executableURL=URL(fileURLWithPath:"/bin/sh")
                helper.arguments=["-c","i=0; while /bin/kill -0 \"$1\" 2>/dev/null && [ \"$i\" -lt 100 ]; do /bin/sleep 0.1; i=$((i+1)); done; if ! /bin/kill -0 \"$1\" 2>/dev/null; then /usr/bin/open -n \"$2\"; fi","macsync-lite-reset",String(ProcessInfo.processInfo.processIdentifier),Bundle.main.bundleURL.path]
                helper.standardInput=FileHandle.nullDevice;helper.standardOutput=FileHandle.nullDevice;helper.standardError=FileHandle.nullDevice
                do{try helper.run()}catch{
                    let alert=NSAlert();alert.messageText="Riavvio manuale necessario";alert.informativeText="Riapri MacSync-Lite per completare l'azzeramento.";alert.runModal()
                }
            }
            NSApp.terminate(nil)
        } catch {
            status="Azzeramento non eseguito: "+error.localizedDescription
            let alert=NSAlert();alert.messageText="Azzeramento non eseguito";alert.informativeText=error.localizedDescription;alert.runModal()
        }
    }
    func togglePause(){paused.toggle()}
    var supportDirectory:URL {state}
    func requestTermination()->NSApplication.TerminateReply {
        if busy {quitPending=true;stop();return .terminateLater}
        return .terminateNow
    }
    func applyStartupWindowPreference(){
        guard !previewOnly,!startupHandled else{return}
        startupHandled=true
        if settings.backgroundAtLogin == true {
            DispatchQueue.main.async{NSApp.windows.filter{$0.title=="MacSync-Lite"}.forEach{$0.orderOut(nil)}}
        }
    }
    func refreshHealth(force:Bool=false){
        guard ready,!previewOnly,!busy,!updateMode,!probeInFlight else{return}
        let now=Date()
        if !force,let lastProbe,now.timeIntervalSince(lastProbe)<30{return}
        lastProbe=now;probeInFlight=true
        let cfg=settings,directory=state
        connecting=cfg.reconnectSMB==true && cfg.pairs.contains{destinationHealth[$0.id] != .ready && $0.destination.hasPrefix("/Volumes/")}
        DispatchQueue.global(qos:.utility).async {
            let outcome=LiteMountRecovery.inspect(pairs:cfg.pairs,expected:cfg.expectedDestinations ?? [:],directory:directory,remount:cfg.reconnectSMB==true)
            DispatchQueue.main.async {
                self.probeInFlight=false;self.connecting=false
                guard self.settings.pairs==cfg.pairs else{self.lastProbe=nil;return}
                let prior=self.destinationHealth
                self.sourceHealth=outcome.sources;self.destinationHealth=outcome.targets
                if !outcome.alternate.isEmpty,self.settings.reconnectSMB==true {
                    self.recoverAlternateMount(outcome);return
                }
                for pair in cfg.pairs where pair.hasDestination {
                    if let health=outcome.targets[pair.id],prior[pair.id] != health,
                       prior[pair.id] != nil || health != .ready {
                        let stamp=Date()
                        self.storeRecord(LiteCycleRecord(kind:"Connessione",started:stamp,finished:stamp,level:health.isReady ? "Completato":"Avviso",message:URL(fileURLWithPath:pair.destination).lastPathComponent+" — "+health.description,counts:nil))
                    }
                }
            }
        }
    }
    private func recoverAlternateMount(_ outcome:LiteMountRecovery.Result){
        guard ready,!busy,!updateMode,!rebindInFlight else{return}
        let previous=settings.pairs.filter(\.isComplete)
        let proposed=previous.map{outcome.alternate[$0.id] ?? $0}
        guard !previous.isEmpty else{return}
        busy=true;rebindInFlight=true;connecting=true
        status="Verifica identità della condivisione rimontata…"
        let directory=state
        DispatchQueue.global(qos:.utility).async {
            let result:Result<Void,Error>=Result{
                let engine=try MirrorEngine(stateDirectory:directory)
                try engine.rebindExistingSMB(previous,to:proposed)
            }
            DispatchQueue.main.async {
                self.rebindInFlight=false;self.busy=false;self.connecting=false
                let stamp=Date()
                switch result{
                case .success:
                    var config=self.settings
                    config.pairs=config.pairs.map{pair in proposed.first{$0.id==pair.id} ?? pair}
                    var expected=config.expectedDestinations ?? [:]
                    for (path,binding) in outcome.alternateBindings{expected[path]=binding}
                    config.expectedDestinations=expected
                    self.settings=config
                    self.status="Condivisione verificata e ricollegata. Impostazioni di mirroring conservate."
                    self.storeRecord(LiteCycleRecord(kind:"Connessione",started:stamp,finished:stamp,level:"Completato",message:self.status,counts:nil))
                case .failure(let error):
                    self.status="Rimontaggio non confermato. Nessuna scrittura autorizzata: "+error.localizedDescription
                    self.storeRecord(LiteCycleRecord(kind:"Connessione",started:stamp,finished:stamp,level:"Avviso",message:self.status,counts:nil))
                }
                if self.quitPending{self.quitPending=false;NSApp.reply(toApplicationShouldTerminate:true)}
                else if case .success=result{self.refreshHealth(force:true)}
            }
        }
    }
    private func configuredReady(audit:Bool,destinationOnly:Bool=false)->Bool {
        if destinationOnly {
            let rows=settings.pairs.filter(\.hasDestination)
            return !rows.isEmpty && rows.allSatisfy{destinationHealth[$0.id] == .ready}
        }
        let rows=settings.pairs.filter{audit ? ($0.hasSource || $0.hasDestination):$0.isComplete}
        if !audit {return rows.contains{sourceHealth[$0.id] == .ready && destinationHealth[$0.id] == .ready}}
        return !rows.isEmpty && rows.allSatisfy{
            (!$0.hasSource || sourceHealth[$0.id] == .ready) && (!$0.hasDestination || destinationHealth[$0.id] == .ready)
        }
    }
    private func tick(){
        refreshHealth()
        guard ready,!busy,!paused,!updateMode,!probeInFlight else{return}
        let now=Date(),calendar=Calendar.current
        switch plan.coordinatedDispatch(now:now,auditDue:nextAudit,consumed:settings.lastAutomaticSyncSlot,
            cycle:settings.coordinatedCycle,auditEnabled:settings.auditEnabled,syncEnabled:settings.syncEnabled,
            hasCompletePair:settings.pairs.contains(where:{ $0.isComplete }),
            destinationReady:configuredReady(audit:true,destinationOnly:true),
            sourceAndTargetReady:configuredReady(audit:false),calendar:calendar) {
        case .independent:break
        case .wait:return
        case .reserve(let cycle):
            settings.coordinatedCycle=cycle
            return
        case .audit(let cycle):
            settings.coordinatedCycle=cycle
            guard ready else{return}
            start(audit:true,destinationOnly:true,automaticAudit:true,coordinatedSlot:cycle.syncSlot)
            return
        case .sync(let cycle):
            var cfg=settings
            cfg.coordinatedCycle=cycle
            cfg.lastAutomaticSyncSlot=max(cfg.lastAutomaticSyncSlot ?? cycle.syncSlot,cycle.syncSlot)
            settings=cfg
            guard ready else{return}
            nextSync=plan.nextUnconsumedSync(after:now,consumed:cfg.lastAutomaticSyncSlot)
            start(audit:false)
            return
        }
        if let due=nextAudit,due<=now {
            guard configuredReady(audit:true) else{return}
            nextAudit=plan.nextAudit(after:now,last:now)
            start(audit:true,automaticAudit:true);return
        }
        if let due=nextSync,due<=now {
            guard configuredReady(audit:false) else{return}
            settings.lastAutomaticSyncSlot=max(settings.lastAutomaticSyncSlot ?? due,due)
            guard ready else{return}
            nextSync=plan.nextUnconsumedSync(after:now,consumed:settings.lastAutomaticSyncSlot)
            start(audit:false)
        }
    }
    func start(audit:Bool,sourceOnly:Bool=false,destinationOnly:Bool=false,automaticAudit:Bool=false,coordinatedSlot:Date?=nil){
        let scheduledAudit=audit && automaticAudit
        if probeInFlight {status="Controllo connessioni in corso.";return}
        let selected=settings.pairs.filter{row in
            sourceOnly ? row.hasSource:destinationOnly ? row.hasDestination:audit ? (row.hasSource || row.hasDestination):row.isComplete
        }
        guard ready else{return}
        guard !busy,!updateMode,!probeInFlight,!selected.isEmpty else{
            if !busy {status=sourceOnly ? "Configurare almeno una sorgente.":destinationOnly ? "Configurare almeno una destinazione.":audit ? "Configurare almeno una cartella.":"Configurare almeno una coppia completa."};return
        }
        let cfg=settings, directory=state, flag=Cancellation(),cycle=UUID()
        let retained=records.map(\.id)
        let began=Date()
        let kind=sourceOnly ? "Scansione sorgente":destinationOnly ? (scheduledAudit ? "Scansione destinazione automatica":"Scansione destinazione"):audit ? "Scansioni archivio":"Sincronizzazione"
        cancel=flag;busy=true;operationStarted=began;progress=LiteProgress(phase:kind,scanning:audit)
        status=kind+" in corso…"
        DispatchQueue.global(qos:.utility).async {
            let outcome:Result<MirrorResult,Error>
            do {
                if audit && !sourceOnly {try LiteMountRecovery.requireExpectedDestinations(pairs:selected.filter(\.hasDestination),expected:cfg.expectedDestinations ?? [:],directory:directory)}
                let engine=try MirrorEngine(stateDirectory:directory,expectedDestinations:cfg.expectedDestinations ?? [:],enableRcloneBatches:true)
                let observe:(LiteProgress)->Void={event in
                    DispatchQueue.main.async {
                        guard self.cancel === flag,self.busy else{return}
                        self.progress=event
                    }
                }
                let value:MirrorResult
                if sourceOnly {value=try engine.scanSources(selected,cancelled:flag.isCancelled,onProgress:observe)}
                else if destinationOnly {value=try engine.scanDestinations(selected,allowStoppedBatch:true,cancelled:flag.isCancelled,onProgress:observe)}
                else if audit {value=try engine.verifyArchive(selected,allowStoppedBatch:true,cancelled:flag.isCancelled,onProgress:observe)}
                else {value=try engine.synchronize(cfg.pairs,mirrorEnabled:cfg.mirror,rectifyNames:cfg.rectify,protection:cfg.mirrorProtection ?? LiteMirrorProtection(),continueOnError:true,cancelled:flag.isCancelled,onProgress:observe,cycle:cycle,retainedCycles:retained)}
                outcome = .success(value)
            } catch {outcome = .failure(error)}
            DispatchQueue.main.async {
                self.busy=false;self.cancel=nil;self.progress=nil;self.operationStarted=nil
                let now=Date()
                switch outcome {
                case .success(let value):
                    if audit {
                        var summary=self.archive.pairs==cfg.pairs ? self.archive:LiteArchiveSummary(pairs:cfg.pairs)
                        if let totals=value.sourceTotals,!destinationOnly {summary.source=totals;summary.sourceDate=now}
                        if let totals=value.destinationTotals {summary.destination=totals;summary.destinationDate=now;summary.destinationCapacity=value.destinationCapacity}
                        self.archive=summary
                        self.status=sourceOnly ? "Scansione sorgente completata.":kind+" completata. Snapshot aggiornato."
                        self.saveArchive()
                    }
                    else {
                        self.lastSync=now
                        self.result=value
                        if let totals=value.sourceTotals,value.sourceTotalsComplete==true {
                            self.archive.source=totals;self.archive.sourceDate=now
                        }
                        if let rows=value.destinationCapacity {self.archive.destinationCapacity=rows}
                        self.saveArchive()
                        self.status="Sincronizzazione completata."
                        if value.errors>0 || value.skippedUnstable>0 || value.skippedFailed>0 || value.deferredDeletions>0 {
                            self.status="Ciclo terminato con avvisi: \(value.errors) errori, \(value.skippedUnstable) file in modifica, \(value.skippedFailed) operazioni rimandate, \(value.deferredDeletions) cancellazioni sospese (possono essere incluse nelle operazioni rimandate)."
                        }
                        if value.recoveredOperations>0 {self.status+=" Operazioni recuperate: \(value.recoveredOperations)."}
                        if let timing=value.batchTimingSummary {self.status+=" "+timing+"."}
                        if let index=value.ancestorIndexSummary {self.status+=" "+index+"."}
                    }
                case .failure(let error):
                    if !audit {self.lastSync=now;self.result=nil;self.archive.destinationCapacity=nil;self.saveArchive()}
                    self.status="Operazione sospesa: "+error.localizedDescription
                }
                let record:LiteCycleRecord
                switch outcome {
                case .success(let value):
                    record=LiteCycleRecord(id:cycle,kind:kind,started:began,finished:now,level:value.errors>0 || value.skippedUnstable>0 || value.skippedFailed>0 || value.deferredDeletions>0 ? "Avviso":"Completato",message:self.status,counts:LiteCounts(value))
                case .failure:
                    record=LiteCycleRecord(id:cycle,kind:kind,started:began,finished:now,level:"Errore",message:self.status,counts:nil)
                }
                if !audit {self.lastCycle=record}
                self.storeRecord(record)
                if scheduledAudit {
                    self.lastAuditAttempt=now
                    let success=record.level=="Completato" && !flag.isCancelled()
                    if success {self.lastAudit=now}
                    self.nextAudit=self.settings.auditEnabled ? self.plan.nextAudit(after:now,last:now):nil
                    if let slot=coordinatedSlot,var coordinated=self.settings.coordinatedCycle,
                       coordinated.syncSlot==slot,coordinated.finishAudit(success:success) {
                        var updated=self.settings
                        updated.coordinatedCycle=coordinated
                        if !success {
                            updated.lastAutomaticSyncSlot=max(updated.lastAutomaticSyncSlot ?? slot,slot)
                            self.status+=" — Sincronizzazione automatica concatenata sospesa."
                        } else {
                            self.status+=" — Sincronizzazione automatica in attesa di avvio."
                        }
                        self.settings=updated
                        self.nextSync=self.plan.nextUnconsumedSync(after:now,consumed:updated.lastAutomaticSyncSlot)
                    }
                }
                if self.quitPending {self.quitPending=false;NSApp.reply(toApplicationShouldTerminate:true)}
                else {self.refreshHealth(force:true)}
            }
        }
    }
    func stop(){if rebindInFlight{return};cancel?.cancel();status="Interruzione richiesta; attesa operazione filesystem…"}
}

private struct LiteArchiveSummary:Codable,Equatable {
    var pairs:[MirrorPair]=[]
    var source:ArchiveTotals?
    var destination:ArchiveTotals?
    var sourceDate:Date?
    var destinationDate:Date?
    var destinationCapacity:[DestinationCapacity]?
}
private struct LiteConfirmation:Identifiable {
    let id=UUID()
    let title:String
    let message:String
    let icon:String
    let button:String
    let destructive:Bool
    let action:()->Void
}
private struct LiteCounts:Codable,Equatable {
    var newFiles:Int?
    var updatedFiles:Int?
    var copied:Int
    var directories:Int
    var deleted:Int
    var renamed:Int
    var skipped:Int
    var errors:Int?
    var deferredDeletions:Int?
    var recoveredOperations:Int?
    var unstableFiles:Int?
    var deferredOperations:Int?
    init(_ r:MirrorResult){newFiles=r.newFiles;updatedFiles=r.updatedFiles;copied=r.copied;directories=r.createdDirectories;deleted=r.deleted;renamed=r.renamed;skipped=r.skippedUnstable+r.skippedFailed;errors=r.errors;deferredDeletions=r.deferredDeletions;recoveredOperations=r.recoveredOperations;unstableFiles=r.skippedUnstable;deferredOperations=r.skippedFailed}
}
private struct LiteCycleRecord:Codable,Identifiable,Equatable {
    var id=UUID()
    var kind:String
    var started:Date
    var finished:Date
    var level:String
    var message:String
    var counts:LiteCounts?
}
private func liteDate(_ date:Date?)->String {
    guard let date else{return "—"}
    let f=DateFormatter()
    f.locale=Locale(identifier:"it_IT")
    f.dateFormat="dd/MM/yyyy · HH:mm"
    return f.string(from:date)
}
private func liteDuration(_ record:LiteCycleRecord)->String {
    let n=max(0,Int(record.finished.timeIntervalSince(record.started)))
    return String(format:"%02d:%02d:%02d",n/3600,(n/60)%60,n%60)
}
enum MacSyncColors {
    static func canvas(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.10, green: 0.12, blue: 0.15) : Color(red: 0.95, green: 0.96, blue: 0.98)
    }
    static func sidebar(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.12, green: 0.14, blue: 0.18) : Color(red: 0.91, green: 0.94, blue: 0.97)
    }
    static func panel(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.15, green: 0.18, blue: 0.22) : .white
    }
    static func inset(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.18, green: 0.21, blue: 0.26) : Color(red: 0.96, green: 0.97, blue: 0.99)
    }
    static func line(_ s: ColorScheme) -> Color {
        s == .dark ? .white.opacity(0.11) : Color(red: 0.82, green: 0.86, blue: 0.91)
    }
    static func blue(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.47, green: 0.72, blue: 1) : Color(red: 0.10, green: 0.34, blue: 0.72)
    }
    static func green(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 0.36, green: 0.86, blue: 0.59) : Color(red: 0.07, green: 0.45, blue: 0.28)
    }
    static func orange(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 1, green: 0.72, blue: 0.38) : Color(red: 0.64, green: 0.32, blue: 0.05)
    }
    static func red(_ s: ColorScheme) -> Color {
        s == .dark ? Color(red: 1, green: 0.52, blue: 0.52) : Color(red: 0.70, green: 0.16, blue: 0.19)
    }
}


private enum LitePage:String,CaseIterable,Identifiable {
    case overview="Panoramica",logs="Registro attività",settings="Impostazioni"
    var id:String{rawValue}
    var icon:String {
        switch self{case .overview:return "house";case .logs:return "list.bullet.rectangle";case .settings:return "gearshape"}
    }
}
private struct LitePanel<Content:View>:View {
    let title:String
    let icon:String
    let content:Content
    let compact:Bool
    @Environment(\.colorScheme) private var scheme
    init(_ title:String,icon:String,compact:Bool=false,@ViewBuilder content:()->Content){self.title=title;self.icon=icon;self.compact=compact;self.content=content()}
    var body:some View {
        VStack(alignment:.leading,spacing:compact ? 6:12){
            HStack(spacing:8){
                Image(systemName:icon).font(.system(size:16,weight:.semibold)).foregroundStyle(MacSyncColors.blue(scheme))
                    .frame(width:28,height:28).background(MacSyncColors.blue(scheme).opacity(0.10),in:RoundedRectangle(cornerRadius:8))
                Text(title).font(.system(size:compact ? 16:17,weight:.semibold))
            }
            content
        }.padding(compact ? 10:14).frame(maxWidth:.infinity,alignment:.topLeading)
         .background(MacSyncColors.panel(scheme),in:RoundedRectangle(cornerRadius:12))
         .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(MacSyncColors.line(scheme),lineWidth:1))
    }
}
private struct LiteFolderZone:View {
    let title:String
    let path:String
    let icon:String
    let choose:()->Void
    let clear:()->Void
    let drop:(URL)->Void
    @State private var targeted=false
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        HStack(spacing:8){
            VStack(alignment:.leading,spacing:3){
                Label(title,systemImage:icon).font(.subheadline.weight(.semibold))
                Button(action:choose){
                    Text(path.isEmpty ? "Trascina una cartella o scegli…":path)
                        .font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                        .frame(maxWidth:.infinity,alignment:.leading)
                }.buttonStyle(.plain).help(path.isEmpty ? "Scegli cartella":path+" — clicca per modificare")
                if path.isEmpty {Button("Scegli…",action:choose).controlSize(.small)}
            }
            if !path.isEmpty {
                Button(action:clear){Image(systemName:"trash").foregroundStyle(MacSyncColors.red(scheme)).font(.system(size:15))}
                    .help("Rimuovi soltanto il percorso dalla configurazione")
                    .accessibilityLabel("Rimuovi percorso "+title)
            }
        }.padding(8).frame(maxWidth:.infinity,minHeight:46,alignment:.leading)
        .background(targeted ? MacSyncColors.blue(scheme).opacity(0.14):MacSyncColors.inset(scheme),in:RoundedRectangle(cornerRadius:8))
        .overlay(RoundedRectangle(cornerRadius:8).strokeBorder(targeted ? MacSyncColors.blue(scheme):MacSyncColors.line(scheme),lineWidth:1))
        .onDrop(of:[UTType.fileURL],isTargeted:$targeted){providers in
            guard providers.count==1,let provider=providers.first else{return false}
            _=provider.loadObject(ofClass:NSURL.self){url,_ in
                guard let url=url as? NSURL else{return}
                let fileURL=url as URL
                DispatchQueue.main.async{drop(fileURL)}
            }
            return true
        }
    }
}
@MainActor private struct Dashboard:View {
    @ObservedObject var model:Model
    @ObservedObject var updates:SoftwareUpdateController
    @ObservedObject var login:LaunchAtLoginController
    let updatesConfigured:Bool
    @State var page:LitePage = .overview
    @State private var confirmMirror=false
    @State private var confirmRename=false
    @State private var remove:MirrorPair?
    @State private var selectedMetric:LiteDetailRequest?
    @State private var query=""
    @State private var filter="Tutti"
    @State private var operation="Tutte"
    @State private var period=7
    @State private var exportError:String?
    @State private var confirmation:LiteConfirmation?
    @Environment(\.colorScheme) private var scheme
    private var version:String{Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.1.0"}
    private var locked:Bool{model.busy || !model.ready || model.updateMode || model.probeInFlight}
    init(model:Model,updates:SoftwareUpdateController,login:LaunchAtLoginController,updatesConfigured:Bool,initialPage:LitePage = .overview){
        self.model=model;self.updates=updates;self.login=login;self.updatesConfigured=updatesConfigured;_page=State(initialValue:initialPage)
    }
    var body:some View {
        HStack(spacing:0){
            sidebar
            Divider()
            VStack(spacing:0){
                if page == .overview {toolbar;Divider()}
                if page == .overview {
                    ViewThatFits(in:.vertical){
                        pageContent.fixedSize(horizontal:false,vertical:true)
                            .frame(maxHeight:.infinity,alignment:.topLeading)
                        ScrollView{pageContent}
                    }
                } else {ScrollView{pageContent}}
            }.frame(maxWidth:.infinity,maxHeight:.infinity).background(MacSyncColors.canvas(scheme))
        }.frame(minWidth:1020,minHeight:720)
        .tint(MacSyncColors.blue(scheme)).toggleStyle(.switch).font(.system(size:13))
        .alert("Attivare il mirroring?",isPresented:$confirmMirror){
            Button("Annulla",role:.cancel){}
            Button("Attiva",role:.destructive){model.settings.mirror=true}
        } message:{Text("I file e le cartelle non più presenti nella sorgente verranno eliminati dalla destinazione. Mantieni un backup indipendente.")}
        .alert("Rettificare i nomi sulla sorgente?",isPresented:$confirmRename){
            Button("Annulla",role:.cancel){}
            Button("Attiva"){model.settings.rectify=true}
        } message:{Text("I nomi incompatibili con Windows verranno modificati esclusivamente sulla sorgente. Le collisioni restano bloccate.")}
        .confirmationDialog("Rimuovere questa coppia?",isPresented:Binding(get:{remove != nil},set:{if !$0{remove=nil}}),titleVisibility:.visible){
            Button("Rimuovi",role:.destructive){if let remove{model.removePair(remove.id)};remove=nil}
        }
        .sheet(item:$confirmation){item in
            LiteConfirmationView(item:item,cancel:{confirmation=nil},accept:{confirmation=nil;item.action()})
        }
        .sheet(item:$selectedMetric){request in
            LiteDetailView(request:request,directory:model.supportDirectory,close:{selectedMetric=nil})
        }
        .alert("Esportazione",isPresented:Binding(get:{exportError != nil},set:{if !$0{exportError=nil}})){
            Button("OK"){exportError=nil}
        } message:{Text(exportError ?? "")}
    }
    private var pageContent:some View {
        VStack(alignment:.leading,spacing:page == .overview ? 8:12){
            VStack(alignment:.leading,spacing:2){
                Text(page.rawValue).font(.system(size:26,weight:.bold))
                Text(page == .overview ? "Stato operativo della sincronizzazione.":page == .logs ? "Storico persistente delle scansioni e sincronizzazioni.":"Configurazione dell’automazione, della sicurezza e degli aggiornamenti.").foregroundStyle(.secondary)
            }
            switch page{case .overview:overview;case .logs:logs;case .settings:settingsPage}
        }.padding(page == .overview ? 12:16).frame(maxWidth:.infinity,alignment:.topLeading)
    }
    private var sidebar:some View {
        VStack(alignment:.leading,spacing:7){
            HStack(spacing:8){
                Group {
                    if let url=Bundle.main.url(forResource:"MacSyncLite",withExtension:"icns"),let image=NSImage(contentsOf:url){
                        Image(nsImage:image).resizable().scaledToFit()
                    } else {Image(systemName:"arrow.triangle.2.circlepath").font(.system(size:24)).foregroundStyle(MacSyncColors.blue(scheme))}
                }.frame(width:38,height:38)
                VStack(alignment:.leading,spacing:2){Text("MacSync-Lite").font(.system(size:19,weight:.bold));Text("Sincronizzazione").font(.caption).foregroundStyle(.secondary)}
            }.padding(.bottom,20)
            ForEach(LitePage.allCases){item in
                Button{page=item}label:{
                    Label(item.rawValue,systemImage:item.icon).font(.system(size:14,weight:page == item ? .semibold:.regular))
                    .frame(maxWidth:.infinity,alignment:.leading).padding(10)
                    .foregroundStyle(page == item ? MacSyncColors.blue(scheme):Color.primary)
                    .background(page == item ? MacSyncColors.blue(scheme).opacity(0.14):Color.clear,in:RoundedRectangle(cornerRadius:8))
                }.buttonStyle(.plain)
            }
            Spacer();Divider()
            Label(model.paused ? "Pianificazione sospesa":model.ready ? "Servizio attivo":"Servizio non disponibile",systemImage:model.paused ? "pause.circle":"circle.fill")
                .font(.subheadline.weight(.medium)).foregroundStyle(model.ready && !model.paused ? MacSyncColors.green(scheme):MacSyncColors.orange(scheme))
            Text("Versione "+version).font(.caption).foregroundStyle(.secondary)
        }.padding(14).frame(width:206).frame(maxHeight:.infinity,alignment:.topLeading).background(MacSyncColors.sidebar(scheme))
    }
    private var toolbar:some View {
        HStack(spacing:9){
            Button{model.start(audit:false)}label:{Label("Sincronizza ora",systemImage:"arrow.triangle.2.circlepath")}.disabled(locked)
            if model.busy {Button{model.stop()}label:{Label("Interrompi",systemImage:"stop.circle")}}
            else {Button{model.togglePause()}label:{Label(model.paused ? "Riprendi":"Sospendi",systemImage:model.paused ? "play":"pause")}.disabled(!model.ready)}
            Spacer()
            Text("Prossimo: "+model.nextOperationLabel).font(.caption.weight(.medium)).foregroundStyle(MacSyncColors.blue(scheme))
        }.padding(10).background(MacSyncColors.panel(scheme))
    }
    private var overview:some View {
        VStack(alignment:.leading,spacing:8){
            operationPanel
            if let coordination=model.coordinatedSyncLabel {
                Label("Sincronizzazione automatica: "+coordination,systemImage:"calendar.badge.clock").font(.caption).foregroundStyle(.secondary)
            }
            LitePanel("Ultima sincronizzazione",icon:"checkmark.circle",compact:true){
                HStack{
                    Text(model.lastCycle.map{liteDate($0.finished)+" · Durata "+liteDuration($0)} ?? "Nessuna sincronizzazione registrata").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if let cycle=model.lastCycle {statusLabel(cycle.level)}
                }
                let c=model.lastCycle?.counts
                HStack(spacing:6){
                    metric("Nuovi",c?.newFiles.map{$0+(c?.directories ?? 0)},"doc.badge.plus",MacSyncColors.green(scheme))
                    metric("Aggiornati",c?.updatedFiles,"doc.on.doc",MacSyncColors.blue(scheme))
                    metric("Eliminati",c?.deleted,"trash",MacSyncColors.orange(scheme))
                    metric("Rettificati",c?.renamed,"pencil",MacSyncColors.blue(scheme))
                    metric("Saltati",c?.skipped,"forward.end",Color.purple)
                    metric("Errori",c?.errors ?? model.lastCycle.map{$0.level=="Errore" ? 1:0},"exclamationmark.triangle",MacSyncColors.red(scheme))
                }
                if let c {
                    HStack(spacing:12){
                        if let deferred=c.deferredDeletions {
                            Label("\(deferred) cancellazioni sospese",systemImage:"shield").foregroundStyle(deferred>0 ? Color.orange : Color.secondary)
                        }
                        if let recovered=c.recoveredOperations {
                            Label("\(recovered) operazioni recuperate",systemImage:"arrow.clockwise").foregroundStyle(recovered>0 ? MacSyncColors.green(scheme) : Color.secondary)
                        }
                        Spacer()
                    }.font(.caption)
                    if let unstable=c.unstableFiles,let failed=c.deferredOperations {
                        Text("File in modifica: \(unstable) · Altre operazioni rimandate: \(failed)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let cycle=model.lastCycle,cycle.level != "Completato" {
                    Text(cycle.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            LitePanel("Cartelle",icon:"folder",compact:true){
                HStack{Text("\(model.settings.pairs.count) coppie configurate").font(.caption).foregroundStyle(.secondary);Spacer();Button{model.addPair()}label:{Label("Aggiungi coppia",systemImage:"plus")}}
                if model.settings.pairs.isEmpty{Text("Aggiungi una coppia di cartelle.").foregroundStyle(.secondary)}
                ForEach(model.settings.pairs){pair in
                    VStack(alignment:.leading,spacing:4){
                        HStack{
                            Text(pair.source.isEmpty ? "Nuova coppia":URL(fileURLWithPath:pair.source).lastPathComponent).font(.subheadline.weight(.semibold))
                            Spacer()
                            healthLabel(pair)
                            Button{remove=pair}label:{Image(systemName:"minus.circle").foregroundStyle(MacSyncColors.red(scheme))}.buttonStyle(.plain).help("Rimuovi coppia")
                        }
                        HStack(spacing:8){
                            LiteFolderZone(title:"Sorgente",path:pair.source,icon:"folder",choose:{model.choose(pair.id,source:true)},clear:{confirmClear(pair,source:true)},drop:{model.setFolder(pair.id,source:true,url:$0)})
                            Image(systemName:"arrow.right").font(.title3).foregroundStyle(MacSyncColors.blue(scheme))
                            LiteFolderZone(title:pair.destination.hasPrefix("/Volumes/") ? "Destinazione montata":"Destinazione",path:pair.destination,icon:"externaldrive",choose:{model.choose(pair.id,source:false)},clear:{confirmClear(pair,source:false)},drop:{model.setFolder(pair.id,source:false,url:$0)})
                        }
                    }.padding(7).background(MacSyncColors.inset(scheme),in:RoundedRectangle(cornerRadius:9))
                }
            }.disabled(locked)
            LitePanel("Dati archivio",icon:"externaldrive",compact:true){
                HStack(alignment:.top,spacing:8){
                    archiveCard(source:true)
                    archiveCard(source:false)
                }
            }
        }
    }
    private func healthLabel(_ pair:MirrorPair)->some View {
        let s=model.sourceHealth[pair.id],t=model.destinationHealth[pair.id]
        let good=s == .ready && t == .ready
        let label=good ? "Collegata":model.connecting ? "Riconnessione…":(t?.description ?? "Da controllare")
        return Label(label,systemImage:good ? "checkmark.circle":model.connecting ? "arrow.triangle.2.circlepath":"exclamationmark.circle")
            .font(.caption2.weight(.medium)).foregroundStyle(good ? MacSyncColors.green(scheme):MacSyncColors.orange(scheme))
            .help("Sorgente: "+(s?.description ?? "Da controllare")+" — Destinazione: "+(t?.description ?? "Da controllare"))
    }
    private var operationPanel:some View {
        HStack(alignment:.center,spacing:10){
            Image(systemName:"arrow.triangle.2.circlepath").font(.system(size:18,weight:.semibold))
                .foregroundStyle(MacSyncColors.blue(scheme)).frame(width:30,height:30)
                .background(MacSyncColors.blue(scheme).opacity(0.10),in:RoundedRectangle(cornerRadius:8))
            VStack(alignment:.leading,spacing:3){
                Text("Operazione attuale").font(.system(size:15,weight:.semibold))
                Text(model.busy ? (model.progress?.phase ?? "In corso"):"In attesa").font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }.frame(width:155,alignment:.leading)
            Divider()
            if model.busy {
                TimelineView(.periodic(from:Date(),by:1)){context in
                    let p=model.progress
                    let elapsed=max(0,context.date.timeIntervalSince(model.operationStarted ?? context.date))
                    let fraction=p.flatMap{v in v.total.flatMap{$0>0 ? min(1.0,Double(v.completed)/Double($0)):nil}}
                    VStack(alignment:.leading,spacing:4){
                        HStack(spacing:8){
                            if let fraction {
                                ProgressView(value:fraction)
                                Text("\(Int(fraction*100))%").font(.caption.weight(.semibold)).monospacedDigit()
                            } else {ProgressView().progressViewStyle(.linear)}
                            if let p {Text(p.total.map{"\(p.completed)/\($0) operazioni"} ?? "\(liteNumber(p.completed)) elementi").font(.caption).monospacedDigit()}
                        }
                        HStack(spacing:8){
                            Label("Trascorso "+duration(elapsed),systemImage:"clock")
                            Divider().frame(height:12)
                            Label("Rimanente "+remaining(p),systemImage:"hourglass")
                            Divider().frame(height:12)
                            Label((p?.scanning == true ? "Velocità ":"Velocità media ")+speed(p),systemImage:"speedometer")
                            Spacer(minLength:0)
                        }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if let p,!p.path.isEmpty {Label(p.path,systemImage:"folder").font(.caption).lineLimit(1).truncationMode(.middle).help(p.path)}
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }
            } else {
                Text(model.status).font(.caption).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).fixedSize(horizontal:false,vertical:true)
            }
        }.padding(10).frame(maxWidth:.infinity,minHeight:64,alignment:.leading)
            .background(MacSyncColors.panel(scheme),in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(MacSyncColors.line(scheme),lineWidth:1))
    }
    private func duration(_ seconds:Double)->String{
        let n=Int(max(0,min(seconds,Double(Int32.max))))
        return String(format:"%02d:%02d:%02d",n/3600,(n/60)%60,n%60)
    }
    private func remaining(_ p:LiteProgress?)->String{
        guard let p,let total=p.total,p.completed>0,total>=p.completed,p.seconds>0 else{return "—"}
        return "≈ "+duration(p.seconds*Double(total-p.completed)/Double(p.completed))
    }
    private func speed(_ p:LiteProgress?)->String{
        guard let p else{return "—"}
        if p.scanning{return p.seconds>0.1 ? liteNumber(Int(Double(p.completed)/p.seconds))+" el./s":"—"}
        if let rate=p.transferBytesPerSecond{return (rate/1_000_000).formatted(.number.precision(.fractionLength(1)).locale(Locale(identifier:"it_IT")))+" MB/s"}
        return "—"
    }
    private func liteNumber(_ n:Int)->String{
        n.formatted(.number.locale(Locale(identifier:"it_IT")))
    }
    private func archiveCard(source:Bool)->some View {
        let totals=source ? model.archive.source:model.archive.destination
        let date=source ? model.archive.sourceDate:model.archive.destinationDate
        let tint=source ? MacSyncColors.blue(scheme):Color.purple
        return VStack(alignment:.leading,spacing:6){
            HStack(alignment:.center,spacing:5){
                Label(source ? "Dati sorgenti":"Dati destinazione",systemImage:source ? "folder":"externaldrive")
                    .font(.subheadline.weight(.semibold)).foregroundStyle(tint)
                Spacer(minLength:0)
                Button{confirmScan(source:source)}label:{
                    Label(source ? "Scansione sorgente":"Scansione destinazione",systemImage:"magnifyingglass").font(.caption)
                }.disabled(locked || model.settings.pairs.isEmpty).tint(tint)
            }
            HStack(spacing:7){
                Label(totals.map{liteNumber($0.folders)+" cartelle"} ?? "— cartelle",systemImage:"folder")
                Divider().frame(height:12)
                Label(totals.map{liteNumber($0.files)+" file"} ?? "— file",systemImage:"doc")
                Divider().frame(height:12)
                Label(totals.map{(Double($0.bytes)/1_000_000_000).formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier:"it_IT")))+" GB"} ?? "— GB",systemImage:"externaldrive")
            }.font(.caption.weight(.medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
            if !source {
                let rows=model.archive.destinationCapacity ?? []
                let minimum=rows.map{100*Double($0.estimatedFreeBytes)/Double($0.totalBytes)}.min()
                Label(minimum.map{"Libero stimato (min.): "+$0.formatted(.number.precision(.fractionLength(1)).locale(Locale(identifier:"it_IT")))+"% · riserva 15%"} ?? "Spazio stimato: non disponibile · riserva 15%",systemImage:"internaldrive")
                    .font(.caption2).foregroundStyle(minimum.map{$0<15} == true ? MacSyncColors.orange(scheme):Color.secondary)
                    .lineLimit(1).minimumScaleFactor(0.8)
                    .help(rows.map{"\($0.volume): \($0.measuredFreeBytes.formatted()) / \($0.totalBytes.formatted()) byte liberi alla scansione; \($0.estimatedFreeBytes.formatted()) byte stimati"}.joined(separator:"\n"))
            }
            Divider()
            Label((source ? "Ultima scansione sorgente: ":"Ultima scansione destinazione: ")+liteDate(date),systemImage:"calendar")
                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }.padding(8).frame(maxWidth:.infinity,alignment:.leading)
            .background(tint.opacity(scheme == .dark ? 0.13:0.065),in:RoundedRectangle(cornerRadius:9))
            .overlay(RoundedRectangle(cornerRadius:9).strokeBorder(tint.opacity(0.23),lineWidth:1))
    }
    private func confirmScan(source:Bool){
        confirmation=LiteConfirmation(title:source ? "Scansione sorgente":"Scansione destinazione",message:source ? "Scansionare le cartelle sorgenti configurate e aggiornare i dati cumulativi? Nessun file verrà modificato. La destinazione non sarà scansionata.":"Scansionare le destinazioni configurate e aggiornare lo snapshot delle coppie complete e i dati cumulativi? Nessun file verrà copiato o eliminato. La prima scansione richiede anche i metadati delle sorgenti.",icon:"magnifyingglass",button:"Avvia scansione",destructive:false,action:{model.start(audit:true,sourceOnly:source,destinationOnly:!source)})
    }
    private func confirmClear(_ pair:MirrorPair,source:Bool){
        confirmation=LiteConfirmation(title:"Rimuovere il percorso?",message:"Verrà rimossa soltanto la configurazione della "+(source ? "sorgente":"destinazione")+". Nessun file o cartella sarà eliminato. Le pianificazioni e il mirroring restano impostati; una nuova coppia richiede la scansione iniziale.",icon:"trash",button:"Rimuovi percorso",destructive:true,action:{model.clearFolder(pair.id,source:source)})
    }
    private func metric(_ label:String,_ count:Int?,_ symbol:String,_ tint:Color)->some View {
        Button{if let cycle=model.lastCycle,let kind=LiteFileEvent.Kind.allCases.first(where:{$0.title==label}){selectedMetric=LiteDetailRequest(cycle:cycle,kind:kind)}}label:{
            HStack(spacing:7){
                Image(systemName:symbol).font(.system(size:22,weight:.medium)).foregroundStyle(tint)
                VStack(alignment:.leading,spacing:2){
                    Text(count.map(liteNumber) ?? "—").font(.system(size:22,weight:.semibold)).monospacedDigit()
                    Text(label).font(.caption).lineLimit(1)
                }
                Spacer(minLength:1)
                Image(systemName:"chevron.right").font(.caption2).foregroundStyle(.secondary)
            }.padding(8).frame(maxWidth:.infinity,alignment:.leading)
                .background(tint.opacity(scheme == .dark ? 0.12:0.055),in:RoundedRectangle(cornerRadius:9))
                .overlay(RoundedRectangle(cornerRadius:9).strokeBorder(tint.opacity(0.22),lineWidth:1))
        }.buttonStyle(.plain).disabled(model.lastCycle==nil)
    }
    private func statusLabel(_ label:String)->some View {
        let color:Color=label=="Completato" ? MacSyncColors.green(scheme):label=="Errore" ? MacSyncColors.red(scheme):MacSyncColors.orange(scheme)
        return Text(label).font(.caption.weight(.semibold)).padding(.horizontal,9).padding(.vertical,4).foregroundStyle(color).background(color.opacity(0.12),in:Capsule())
    }
    private var settingsPage:some View {
        VStack(alignment:.leading,spacing:12){
            LitePanel("Pianificazione",icon:"calendar"){
                HStack(alignment:.top,spacing:16){
                    VStack(alignment:.leading,spacing:10){
                        Toggle("Sincronizzazione automatica",isOn:$model.settings.syncEnabled)
                        Picker("Frequenza",selection:Binding(get:{model.plan.weekdays.count==7 ? "daily":"week"},set:{v in model.changePlan{$0.weekdays=v=="daily" ? Set(1...7):[2,3,4,5,6]}})){
                            Text("Giornaliera").tag("daily");Text("Giorni specifici").tag("week")
                        }.pickerStyle(.segmented)
                        HStack(spacing:5){
                            ForEach([2,3,4,5,6,7,1],id:\.self){day in
                                Button{
                                    model.changePlan{p in if p.weekdays.contains(day){if p.weekdays.count>1{p.weekdays.remove(day)}}else{p.weekdays.insert(day)}}
                                }label:{Text(["Dom","Lun","Mar","Mer","Gio","Ven","Sab"][day-1]).font(.caption.weight(.medium)).frame(maxWidth:.infinity).padding(.vertical,7).background(model.plan.weekdays.contains(day) ? MacSyncColors.blue(scheme).opacity(0.19):MacSyncColors.inset(scheme),in:RoundedRectangle(cornerRadius:6)).foregroundStyle(model.plan.weekdays.contains(day) ? MacSyncColors.blue(scheme):Color.primary)}.buttonStyle(.plain)
                            }
                        }
                        timeEditor(audit:false)
                        Text("Prossima: "+(model.coordinatedSyncLabel ?? liteDate(model.nextSync))).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:.topLeading)
                    Divider()
                    VStack(alignment:.leading,spacing:10){
                        Toggle("Scansioni automatiche",isOn:$model.settings.auditEnabled)
                        HStack{Text("Ogni");Stepper("\(model.plan.auditDays) giorni",value:Binding(get:{model.plan.auditDays},set:{v in model.changePlan{$0.auditDays=v}}),in:1...365)}
                        timeEditor(audit:true)
                        Text("Prossima: "+liteDate(model.nextAudit)).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:.topLeading)
                }
                Divider()
                Toggle("Coordina scansione destinazione e sincronizzazione",isOn:Binding(get:{model.plan.coordinatesSameDay},set:{v in model.changePlan{$0.coordinateSameDay=v}}))
                Label("Nello stesso giorno: scansione destinazione, poi sincronizzazione immediata (scansione sorgenti e trasferimenti), indipendentemente dagli orari. Un errore o annullamento sospende il ciclo concatenato.",systemImage:"info.circle").font(.caption).foregroundStyle(.secondary)
                Text("Le operazioni pianificate saltate mentre il Mac o l’app erano spenti non vengono recuperate all’avvio. Si riprende dalla prossima scadenza.").font(.caption).foregroundStyle(.secondary)
            }.disabled(locked)
            LitePanel("Avvio e background",icon:"power"){
                Toggle("Avvia al login macOS",isOn:Binding(get:{login.enabled},set:{login.setEnabled($0)})).disabled(!login.isAvailable || locked)
                Text(login.statusMessage).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button("Apri Elementi login"){login.openSystemSettings()}
                    Button("Verifica registrazione"){login.refresh()}
                    Button("Ripara registrazione…"){confirmation=LiteConfirmation(title:"Riparare l’avvio al login?",message:"Registra nuovamente questa copia di MacSync-Lite in macOS. Se è richiesta l’autorizzazione, confermala in Elementi login.",icon:"power",button:"Ripara",destructive:false,action:{login.repairRegistration()})}.disabled(!login.isAvailable || locked)
                }
                Text("L’avvio automatico avviene al login dell’utente, non prima dell’accesso. Installa l’app in Applicazioni, non avviarla dal DMG.").font(.caption).foregroundStyle(.secondary)
                Divider()
                Toggle("Avvia in background",isOn:Binding(get:{model.settings.backgroundAtLogin ?? false},set:{model.settings.backgroundAtLogin=$0})).disabled(locked)
                Toggle("Ricollega automaticamente destinazioni SMB",isOn:Binding(get:{model.settings.reconnectSMB ?? false},set:{model.settings.reconnectSMB=$0;model.refreshHealth(force:true)})).disabled(locked)
                Text("Usa le credenziali autorizzate da macOS. Se VPN o Portachiavi non sono disponibili, attende e riprova. Non accetta un volume diverso.").font(.caption).foregroundStyle(.secondary)
                Button("Controlla connessioni"){model.refreshHealth(force:true)}.disabled(locked)
            }
            HStack(alignment:.top,spacing:12){
                LitePanel("Sicurezza",icon:"checkmark.shield"){
                    Toggle("Cancellazioni speculari",isOn:Binding(get:{model.settings.mirror},set:{v in if v{confirmMirror=true}else{model.settings.mirror=false}}))
                    Toggle("Rettifica automatica nomi incompatibili",isOn:Binding(get:{model.settings.rectify},set:{v in if v{confirmRename=true}else{model.settings.rectify=false}}))
                    Divider()
                    Toggle("Proteggi sorgente completamente vuota",isOn:Binding(get:{(model.settings.mirrorProtection ?? LiteMirrorProtection()).protectEmptySource},set:{v in var p=model.settings.mirrorProtection ?? LiteMirrorProtection();p.protectEmptySource=v;model.settings.mirrorProtection=p}))
                    Toggle("Limite assoluto cancellazioni",isOn:Binding(get:{(model.settings.mirrorProtection ?? LiteMirrorProtection()).protectAbsolute},set:{v in var p=model.settings.mirrorProtection ?? LiteMirrorProtection();p.protectAbsolute=v;model.settings.mirrorProtection=p}))
                    Stepper("Limite: \((model.settings.mirrorProtection ?? LiteMirrorProtection()).absoluteLimit)",value:Binding(get:{(model.settings.mirrorProtection ?? LiteMirrorProtection()).absoluteLimit},set:{v in var p=model.settings.mirrorProtection ?? LiteMirrorProtection();p.absoluteLimit=v;model.settings.mirrorProtection=p}),in:1...1000000,step:100)
                    Toggle("Limite percentuale (da 100 elementi)",isOn:Binding(get:{(model.settings.mirrorProtection ?? LiteMirrorProtection()).protectFraction},set:{v in var p=model.settings.mirrorProtection ?? LiteMirrorProtection();p.protectFraction=v;model.settings.mirrorProtection=p}))
                    Stepper("Percentuale: \((model.settings.mirrorProtection ?? LiteMirrorProtection()).percentLimit)%",value:Binding(get:{(model.settings.mirrorProtection ?? LiteMirrorProtection()).percentLimit},set:{v in var p=model.settings.mirrorProtection ?? LiteMirrorProtection();p.percentLimit=v;model.settings.mirrorProtection=p}),in:1...100)
                    Text("Lo snapshot viene aggiornato ad ogni operazione confermata. Le scansioni aggiornano i dati archivio; la scansione destinazione aggiorna lo snapshot.").font(.caption).foregroundStyle(.secondary)
                }.disabled(locked)
                LitePanel("Aggiornamenti",icon:"arrow.clockwise"){
                    Toggle("Verifica aggiornamenti automatica",isOn:Binding(get:{updates.automatic},set:{updates.setAutomatic($0)}))
                    Text("Versione installata: "+version).font(.caption).foregroundStyle(.secondary)
                    Text(updates.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Button("Verifica aggiornamenti"){updates.check()}.disabled(updates.checking)
                    if updates.available != nil{Button("Aggiorna…"){updates.showAvailable()}}
                }.disabled(!updatesConfigured || locked)
            }
            LitePanel("Manutenzione",icon:"trash"){
                Text("Elimina configurazione, snapshot, registro e backup interni di MacSync-Lite. Non modifica sorgenti, destinazioni o Portachiavi.").font(.caption).foregroundStyle(.secondary)
                Button("Azzera dati…",role:.destructive){
                    confirmation=LiteConfirmation(title:"Azzerare i dati di MacSync-Lite?",message:"Il programma chiuderà e si riavvierà con una configurazione vuota. I file sincronizzati e i dati di MacSync originale restano intatti.",icon:"trash",button:"Azzera e riavvia",destructive:true,action:{model.resetApplicationData()})
                }
                if !model.ready {Text(model.status).font(.caption).foregroundStyle(.secondary)}
            }.disabled(!model.canReset)
        }
    }
    private func timeEditor(audit:Bool)->some View {
        HStack{
            Text("Orario")
            Picker("Ora",selection:Binding(get:{audit ? model.plan.auditHour:model.plan.syncHour},set:{v in model.changePlan{if audit{$0.auditHour=v}else{$0.syncHour=v}}})){
                ForEach(0..<24){Text(String(format:"%02d",$0)).tag($0)}
            }.labelsHidden().frame(width:62)
            Text(":")
            Picker("Minuti",selection:Binding(get:{audit ? model.plan.auditMinute:model.plan.syncMinute},set:{v in model.changePlan{if audit{$0.auditMinute=v}else{$0.syncMinute=v}}})){
                ForEach(0..<60){Text(String(format:"%02d",$0)).tag($0)}
            }.labelsHidden().frame(width:62)
        }
    }
    private var filtered:[LiteCycleRecord] {
        let now=Date()
        return model.records.filter{r in
            (period==0 || r.finished>=now.addingTimeInterval(-Double(period)*86400)) &&
            (filter=="Tutti" || r.level==filter) && (operation=="Tutte" || r.kind==operation) &&
            (query.isEmpty || (r.kind+" "+r.message+" "+liteDate(r.finished)).localizedCaseInsensitiveContains(query))
        }
    }
    private var logs:some View {
        VStack(alignment:.leading,spacing:12){
            HStack(spacing:12){
                LitePanel("Operazioni",icon:"list.bullet"){Text("\(model.records.count)").font(.title.bold())}
                LitePanel("Completate",icon:"checkmark.circle"){Text("\(model.records.filter{$0.level=="Completato"}.count)").font(.title.bold()).foregroundStyle(MacSyncColors.green(scheme))}
                LitePanel("Avvisi / errori",icon:"exclamationmark.triangle"){Text("\(model.records.filter{$0.level != "Completato"}.count)").font(.title.bold()).foregroundStyle(MacSyncColors.orange(scheme))}
            }
            LitePanel("Storico",icon:"doc.text"){
                HStack{
                    Picker("Periodo",selection:$period){Text("Ultimi 7 giorni").tag(7);Text("Ultimi 30 giorni").tag(30);Text("Tutti").tag(0)}.labelsHidden()
                    Picker("Esito",selection:$filter){ForEach(["Tutti","Completato","Avviso","Errore"],id:\.self){Text($0).tag($0)}}.labelsHidden()
                    Picker("Operazione",selection:$operation){ForEach(["Tutte","Sincronizzazione","Scansioni archivio","Scansione sorgente","Scansione destinazione","Verifica archivio","Connessione"],id:\.self){Text($0).tag($0)}}.labelsHidden()
                    TextField("Cerca…",text:$query).textFieldStyle(.roundedBorder)
                    Menu{Button("Esporta TXT…"){export(csv:false)};Button("Esporta CSV…"){export(csv:true)}}label:{Label("Esporta log…",systemImage:"square.and.arrow.up")}
                }
                HStack{Text("Data e ora").frame(width:146,alignment:.leading);Text("Esito").frame(width:100,alignment:.leading);Text("Operazione");Spacer()}.font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Divider()
                if filtered.isEmpty{Text("Nessuna attività corrispondente.").foregroundStyle(.secondary).padding(12)}
                ForEach(filtered){r in
                    HStack(alignment:.top,spacing:10){
                        Text(liteDate(r.finished)).font(.caption).frame(width:146,alignment:.leading)
                        statusLabel(r.level).frame(width:90,alignment:.leading)
                        VStack(alignment:.leading,spacing:4){Text(r.kind).fontWeight(.semibold);Text(r.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled);if let c=r.counts,r.kind=="Sincronizzazione"{Text("\(c.copied) copie · \(c.directories) cartelle · \(c.deleted) eliminati · \(c.renamed) rettificati · \(c.skipped) saltati").font(.caption);if let deferred=c.deferredDeletions,let recovered=c.recoveredOperations{Text("\(deferred) cancellazioni sospese · \(recovered) operazioni recuperate").font(.caption).foregroundStyle(.secondary)}}}
                        Spacer()
                        if r.kind=="Sincronizzazione" {Button("Dettagli…"){selectedMetric=LiteDetailRequest(cycle:r,kind:.new)}.controlSize(.small)}
                    }
                    Divider()
                }
                Text("\(filtered.count) eventi visualizzati · \(model.records.count) totali").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func export(csv:Bool){
        let panel=NSSavePanel();panel.allowedContentTypes=[csv ? .commaSeparatedText:.plainText];panel.nameFieldStringValue="MacSync-Lite-log."+(csv ? "csv":"txt")
        panel.message="Il registro include i dettagli dei file, i percorsi e i motivi degli errori. Verificalo prima di condividerlo."
        guard panel.runModal() == .OK,let url=panel.url else{return}
        let records=filtered, directory=model.supportDirectory
        DispatchQueue.global(qos:.utility).async {
            let formatter=ISO8601DateFormatter()
            let temporary=url.deletingLastPathComponent().appendingPathComponent(".macsync-export-"+UUID().uuidString)
            do {
                guard FileManager.default.createFile(atPath:temporary.path,contents:nil,attributes:[.posixPermissions:0o600]) else{throw CocoaError(.fileWriteUnknown)}
                defer{try? FileManager.default.removeItem(at:temporary)}
                let file=try FileHandle(forWritingTo:temporary)
                defer{try? file.close()}
                func write(_ fields:[String])throws{try file.write(contentsOf:Data(LiteLogExport.row(fields,csv:csv).utf8))}
                if csv{try write(LiteLogExport.header)}
                for record in records {
                    try write([formatter.string(from:record.finished),record.level,record.kind,record.message,record.id.uuidString,"Riepilogo","","","","","",""])
                    if record.kind=="Sincronizzazione" {
                        do {
                            try LiteLogExport.details(stateDirectory:directory,cycle:record.id){event in
                                let level=event.kind == .error ? "Errore":event.kind == .skipped ? "Avviso":"Completato"
                                try write([formatter.string(from:event.at),level,event.kind.title,event.message,record.id.uuidString,"Dettaglio",event.path,event.sourceRoot,event.destinationRoot,event.renamedPath ?? "",event.bytes.map{String($0)} ?? "",event.sourceRelativePath ?? event.path])
                            }
                        } catch {
                            try write([formatter.string(from:record.finished),"Avviso","Dettagli non disponibili",error.localizedDescription,record.id.uuidString,"Dettaglio","","","","","",""])
                        }
                    }
                }
                try file.synchronize()
                if FileManager.default.fileExists(atPath:url.path) {
                    _=try FileManager.default.replaceItemAt(url,withItemAt:temporary)
                } else{try FileManager.default.moveItem(at:temporary,to:url)}
            } catch {DispatchQueue.main.async{exportError=error.localizedDescription}}
        }
    }

}
@MainActor private struct LiteConfirmationView:View {
    let item:LiteConfirmation
    let cancel:()->Void
    let accept:()->Void
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        LitePanel(item.title,icon:item.icon){
            Text(item.message).fixedSize(horizontal:false,vertical:true)
            HStack{
                Spacer()
                Button("Annulla",action:cancel).keyboardShortcut(.cancelAction)
                if item.destructive{Button(item.button,role:.destructive,action:accept)}
                else{Button(item.button,action:accept).buttonStyle(.borderedProminent)}
            }
        }.padding(14).frame(width:480).background(MacSyncColors.canvas(scheme))
    }
}

private struct LiteDetailRequest:Identifiable {
    let cycle:LiteCycleRecord
    let kind:LiteFileEvent.Kind
    var id:UUID {cycle.id}
}
@MainActor private struct LiteDetailView:View {
    let request:LiteDetailRequest
    let directory:URL
    let close:()->Void
    @State private var category:LiteFileEvent.Kind
    @State private var query=""
    @State private var offset=0
    @State private var rows:[LiteFileEvent]=[]
    @State private var more=false
    @State private var loading=false
    @State private var error:String?
    @Environment(\.colorScheme) private var scheme
    init(request:LiteDetailRequest,directory:URL,close:@escaping()->Void){
        self.request=request;self.directory=directory;self.close=close;_category=State(initialValue:request.kind)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10){
            LitePanel("Dettagli sincronizzazione",icon:"doc.text"){
                Text(liteDate(request.cycle.finished)+" · "+request.cycle.level).font(.caption).foregroundStyle(.secondary)
                Picker("Operazione",selection:$category){ForEach(LiteFileEvent.Kind.allCases,id:\.self){Text($0.title).tag($0)}}.pickerStyle(.segmented)
                HStack{
                    TextField("Cerca percorso…",text:$query).textFieldStyle(.roundedBorder)
                    if loading{ProgressView().controlSize(.small)}
                    Text("Pagina \(offset/100+1)").font(.caption)
                }
                Divider()
                if let error{Text(error).foregroundStyle(MacSyncColors.red(scheme)).font(.caption)}
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:8){
                        if rows.isEmpty && !loading {Text("Nessuna voce registrata per questa categoria. I cicli delle versioni precedenti non contengono i dettagli.").foregroundStyle(.secondary)}
                        ForEach(rows){item in
                            VStack(alignment:.leading,spacing:5){
                                Label(item.path.isEmpty ? "Errore del ciclo":item.path,systemImage:item.kind == .deleted ? "trash":"doc").font(.subheadline.weight(.semibold)).textSelection(.enabled)
                                if let renamed=item.renamedPath{Text("→ "+renamed).font(.caption)}
                                if !item.message.isEmpty{Text(item.message).font(.caption).foregroundStyle(.secondary)}
                                if !item.sourceRoot.isEmpty{Text("Sorgente: "+item.sourceRoot).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)}
                                if !item.destinationRoot.isEmpty{Text("Destinazione: "+item.destinationRoot).font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)}
                                HStack{
                                    Menu("Sorgente"){Button("Mostra nel Finder"){open(item.sourceURL,finder:true)};Button("Apri con app predefinita"){open(item.sourceURL,finder:false)}}.disabled(item.sourceURL==nil)
                                    Menu("Destinazione"){Button("Mostra nel Finder"){open(item.destinationURL,finder:true)};Button("Apri con app predefinita"){open(item.destinationURL,finder:false)}}.disabled(item.destinationURL==nil || item.kind == .deleted)
                                    Spacer()
                                    if let bytes=item.bytes{Text(ByteCountFormatter.string(fromByteCount:bytes,countStyle:.file)).font(.caption)}
                                }.controlSize(.small)
                            }.padding(9).frame(maxWidth:.infinity,alignment:.leading).background(MacSyncColors.inset(scheme),in:RoundedRectangle(cornerRadius:8))
                        }
                    }
                }.frame(minHeight:280,maxHeight:410)
                HStack{
                    Button("Precedente"){offset=max(0,offset-100)}.disabled(offset==0 || loading)
                    Button("Successiva"){offset+=100}.disabled(!more || loading)
                    Spacer()
                    Button("Chiudi",action:close).keyboardShortcut(.cancelAction)
                }
            }
        }.padding(14).frame(width:760).background(MacSyncColors.canvas(scheme))
        .onChange(of:category){_ in offset=0}
        .onChange(of:query){_ in offset=0}
        .task(id:category.rawValue+"|"+query+"|"+String(offset)){
            let c=category,q=query,o=offset,d=directory,id=request.cycle.id
            loading=true;error=nil
            let result=await Task.detached(priority:.utility){Result{try LiteFileHistory.events(stateDirectory:d,cycle:id,kind:c,query:q,offset:o,limit:101)}}.value
            guard !Task.isCancelled else{return}
            loading=false
            switch result{case .success(let items):rows=Array(items.prefix(100));more=items.count>100
            case .failure(let issue):rows=[];more=false;error=issue.localizedDescription}
        }
    }
    private func open(_ url:URL?,finder:Bool){
        guard let url else{return}
        DispatchQueue.global(qos:.utility).async {
            let exists=FileManager.default.fileExists(atPath:url.path)
            DispatchQueue.main.async {
                guard exists else{error="Il percorso non è più disponibile.";return}
                if finder{NSWorkspace.shared.activateFileViewerSelecting([url])}
                else if !NSWorkspace.shared.open(url){error="Impossibile aprire il file."}
            }
        }
    }
}
@MainActor private final class LiteTerminationDelegate:NSObject,NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender:NSApplication)->Bool{false}
    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply{Model.current?.requestTermination() ?? .terminateNow}
}
@MainActor private final class LiteRuntime:ObservableObject {
    let model=Model()
    let updates=SoftwareUpdateController()
    let login=LaunchAtLoginController()
    private var observers:[NSObjectProtocol]=[]
    var updatesConfigured:Bool {Bundle.main.object(forInfoDictionaryKey:"MacSyncLiteProductionTrust") as? Bool == true}
    init(){
        updates.onPrepareSignedUpdate={[weak self] release in
            guard let self else{return}
            self.model.prepareUpdate(release)
            if self.model.updateMode{self.updates.stop()}
        }
        if updatesConfigured {updates.start()}
        // Runtime-owned observations stay active with the configuration
        // window closed, including background login launches.
        for notification in [NSWorkspace.didWakeNotification,NSWorkspace.didMountNotification,NSWorkspace.didUnmountNotification] {
            observers.append(NSWorkspace.shared.notificationCenter.addObserver(forName:notification,object:nil,queue:.main){[weak self] _ in
                Task { @MainActor in self?.model.refreshHealth(force:true);self?.login.refresh() }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName:NSApplication.didBecomeActiveNotification,object:nil,queue:.main){[weak self] _ in
            Task { @MainActor in self?.login.refresh() }
        })
    }
}
@MainActor private struct LiteStatusMenu:View {
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model:Model
    @ObservedObject var updates:SoftwareUpdateController
    let updatesConfigured:Bool
    var body:some View {
        VStack(alignment:.leading,spacing:8){
            Text("MacSync-Lite").font(.headline)
            Text(model.status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Button("Apri configurazione…"){
                openWindow(id:"configuration")
                NSApp.activate(ignoringOtherApps:true)
                if let window=NSApp.windows.first(where:{$0.title=="MacSync-Lite"}){window.deminiaturize(nil);window.makeKeyAndOrderFront(nil)}
            }
            Button("Sincronizza ora"){model.start(audit:false)}.disabled(model.busy || !model.ready || model.connecting)
            Button(model.paused ? "Riprendi pianificazioni":"Sospendi pianificazioni"){model.togglePause()}
            Button("Controlla connessioni"){model.refreshHealth(force:true)}.disabled(model.busy)
            if model.busy {Button("Interrompi"){model.stop()}}
            Divider()
            Button("Verifica aggiornamenti…"){updates.check()}.disabled(!updatesConfigured || model.busy || model.updateMode || updates.checking)
            Button("Esci"){NSApp.terminate(nil)}
        }.padding(12).frame(width:260)
    }
}
@main @MainActor struct LiteApp:App {
    @NSApplicationDelegateAdaptor(LiteTerminationDelegate.self) private var delegate
    @StateObject private var runtime=LiteRuntime()
    var body:some Scene {
        Window("MacSync-Lite",id:"configuration"){
            Dashboard(model:runtime.model,updates:runtime.updates,login:runtime.login,updatesConfigured:runtime.updatesConfigured)
                .task{runtime.model.applyStartupWindowPreference()}
                .onAppear{runtime.login.refresh()}
        }.defaultSize(width:1180,height:820)
        MenuBarExtra{
            LiteStatusMenu(model:runtime.model,updates:runtime.updates,updatesConfigured:runtime.updatesConfigured)
        }label:{Label("MacSync-Lite",systemImage:"arrow.triangle.2.circlepath")}
        .menuBarExtraStyle(.window)
    }
}
