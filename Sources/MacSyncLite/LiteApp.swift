import SwiftUI
import AppKit
import MacSyncLiteCore
import UniformTypeIdentifiers

private struct Settings: Codable, Equatable {
    var pairs:[MirrorPair]=[]
    var mirror=false
    var rectify=false
    var auditEnabled=false
    var syncEnabled=false
    var audit=SyncSchedule(frequency:.weekly,interval:1,hour:9,minute:0,weekday:2)
    var sync=SyncSchedule.standard
    // Optional fields permit decoding the pre-redesign configuration.
    var calendarPlan:LiteCalendarPlan?
    var backgroundAtLogin:Bool?
    var reconnectSMB:Bool?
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
            if settings.calendarPlan != oldValue.calendarPlan || settings.auditEnabled != oldValue.auditEnabled || settings.syncEnabled != oldValue.syncEnabled {
                refreshCalendar(now:Date())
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
    @Published var lastCycle:LiteCycleRecord?
    @Published var records:[LiteCycleRecord]=[]
    @Published var paused=false
    @Published var previewOnly=false
    private var auditFailureDate:Date?
    private var lastAuditAttempt:Date?
    var auditFailedToday:Bool {auditFailureDate.map{Calendar.current.isDateInToday($0)} ?? false}
    @Published var ready=false
    @Published var updateMode=false
    private var updateSession:SignedUpdateSession?
    @Published var log:[String]=[]
    private let state=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appendingPathComponent("MacSync-Lite",isDirectory:true)
    private var appLock:ExclusiveArchiveLock?
    private var timer:Timer?
    private var cancel:Cancellation?
    init(previewOnly:Bool=false) {
        self.previewOnly=previewOnly
        if previewOnly {ready=true;return}
        do {
            try FileManager.default.createDirectory(at:state,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
            appLock=try ExclusiveArchiveLock(url:state.appendingPathComponent("application.lock"))
            let file=state.appendingPathComponent("settings.json")
            if FileManager.default.fileExists(atPath:file.path) {
                settings=try JSONDecoder().decode(Settings.self,from:Data(contentsOf:file))
            }
            ready=true
            if let data=try? Data(contentsOf:state.appendingPathComponent("activity.json")),
               let history=try? JSONDecoder().decode([LiteCycleRecord].self,from:data) {
                records=history
                lastCycle=history.first{$0.kind == "Sincronizzazione"}
                lastSync=lastCycle?.finished
                lastAudit=history.first{$0.kind == "Verifica archivio" && $0.level == "Completato"}?.finished
                let latestAudit=history.first{$0.kind == "Verifica archivio"}
                lastAuditAttempt=latestAudit?.finished
                if latestAudit?.level=="Errore"{auditFailureDate=latestAudit?.finished}
            }
            if settings.calendarPlan == nil {
                // Do not silently convert old minute schedules into unattended daily writes.
                settings.syncEnabled=false
                settings.auditEnabled=false
                settings.calendarPlan=LiteCalendarPlan()
            }
            let now=Date()
            refreshCalendar(now:now)
            timer=Timer.scheduledTimer(withTimeInterval:1,repeats:true){[weak self] _ in
                Task { @MainActor in self?.tick() }
            }
        } catch { status=error.localizedDescription }
    }
    var plan:LiteCalendarPlan { settings.calendarPlan ?? LiteCalendarPlan() }
    func changePlan(_ edit:(inout LiteCalendarPlan)->Void) {
        var value=plan
        edit(&value)
        settings.calendarPlan=value
    }
    private func refreshCalendar(now:Date) {
        nextAudit=settings.auditEnabled ? plan.nextAudit(after:now,last:lastAuditAttempt ?? lastAudit):nil
        nextSync=settings.syncEnabled ? plan.nextSync(after:now):nil
    }
    private func storeRecord(_ value:LiteCycleRecord) {
        records.insert(value,at:0)
        if records.count>1000 {records.removeLast(records.count-1000)}
        guard !previewOnly,appLock != nil else{return}
        do {try JSONEncoder().encode(records).write(to:state.appendingPathComponent("activity.json"),options:.atomic)}
        catch{status+=" — Registro attività non salvato: "+error.localizedDescription}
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
        settings.mirror=false;settings.syncEnabled=false;settings.auditEnabled=false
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
        guard ready,!busy,!updateMode else{return}
        settings.pairs.removeAll{$0.id==id}
        settings.mirror=false;settings.syncEnabled=false;settings.auditEnabled=false
    }
    func togglePause(){paused.toggle()}
    private func tick(){
        guard ready,!busy,!paused,!updateMode else{return}
        let now=Date(),calendar=Calendar.current
        if let due=nextAudit,due<=now {
            nextAudit=plan.nextAudit(after:now,last:now)
            start(audit:true);return
        }
        if let due=nextSync,due<=now {
            // Audit takes precedence on a shared day even if its configured time is later.
            if let audit=nextAudit,calendar.isDate(audit,inSameDayAs:due) {return}
            if auditFailedToday {nextSync=plan.nextSync(after:now);return}
            nextSync=plan.nextSync(after:now)
            start(audit:false)
        }
    }
    func start(audit:Bool){
        guard ready,!busy,!settings.pairs.isEmpty,settings.pairs.allSatisfy({!$0.source.isEmpty && !$0.destination.isEmpty}) else{
            if !busy {status="Configurare entrambe le cartelle di ogni coppia."};return
        }
        let cfg=settings, directory=state, flag=Cancellation()
        let began=Date()
        cancel=flag;busy=true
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
                    if audit {self.lastAudit=now;self.auditFailureDate=nil;self.status="Verifica completata. Snapshot aggiornato."}
                    else {
                        self.lastSync=now
                        self.result=value
                        self.status=value.skippedUnstable>0 ? "Copie completate; file in modifica rimandati e cancellazioni sospese." : "Sincronizzazione completata."
                    }
                case .failure(let error):
                    if audit {self.auditFailureDate=now}
                    else {self.lastSync=now;self.result=nil}
                    self.status="Operazione sospesa: "+error.localizedDescription
                }
                let record:LiteCycleRecord
                switch outcome {
                case .success(let value):
                    record=LiteCycleRecord(kind:audit ? "Verifica archivio":"Sincronizzazione",started:began,finished:now,level:value.skippedUnstable>0 ? "Avviso":"Completato",message:self.status,counts:LiteCounts(value))
                case .failure:
                    record=LiteCycleRecord(kind:audit ? "Verifica archivio":"Sincronizzazione",started:began,finished:now,level:"Errore",message:self.status,counts:nil)
                }
                if !audit {self.lastCycle=record}
                self.storeRecord(record)
                if audit {
                    self.lastAuditAttempt=now
                    self.nextAudit=self.settings.auditEnabled ? self.plan.nextAudit(after:now,last:now):nil
                    // Preserve a synchronization waiting for today's audit.
                    if self.auditFailedToday,let next=self.nextSync,Calendar.current.isDate(next,inSameDayAs:now) {
                        self.nextSync=self.plan.nextSync(after:now)
                    }
                } else if let next=self.nextSync,next<=now {self.nextSync=self.plan.nextSync(after:now)}
            }
        }
    }
    func stop(){cancel?.cancel();status="Interruzione richiesta; attesa operazione filesystem…"}
}

private struct LiteCounts:Codable,Equatable {
    var copied:Int
    var directories:Int
    var deleted:Int
    var renamed:Int
    var skipped:Int
    init(_ r:MirrorResult){copied=r.copied;directories=r.createdDirectories;deleted=r.deleted;renamed=r.renamed;skipped=r.skippedUnstable}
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
    @Environment(\.colorScheme) private var scheme
    init(_ title:String,icon:String,@ViewBuilder content:()->Content){self.title=title;self.icon=icon;self.content=content()}
    var body:some View {
        VStack(alignment:.leading,spacing:12){
            HStack(spacing:8){
                Image(systemName:icon).font(.system(size:16,weight:.semibold)).foregroundStyle(MacSyncColors.blue(scheme))
                    .frame(width:28,height:28).background(MacSyncColors.blue(scheme).opacity(0.10),in:RoundedRectangle(cornerRadius:8))
                Text(title).font(.system(size:17,weight:.semibold))
            }
            content
        }.padding(14).frame(maxWidth:.infinity,alignment:.topLeading)
         .background(MacSyncColors.panel(scheme),in:RoundedRectangle(cornerRadius:12))
         .overlay(RoundedRectangle(cornerRadius:12).strokeBorder(MacSyncColors.line(scheme),lineWidth:1))
    }
}
private struct LiteFolderZone:View {
    let title:String
    let path:String
    let icon:String
    let choose:()->Void
    let drop:(URL)->Void
    @State private var targeted=false
    @Environment(\.colorScheme) private var scheme
    var body:some View {
        VStack(alignment:.leading,spacing:5){
            Label(title,systemImage:icon).font(.subheadline.weight(.semibold))
            Text(path.isEmpty ? "Trascina una cartella o seleziona…":path).font(.caption).textSelection(.enabled).lineLimit(3).foregroundStyle(.secondary)
            Button("Scegli…",action:choose).controlSize(.small)
        }.padding(10).frame(maxWidth:.infinity,minHeight:84,alignment:.topLeading)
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
    @State private var selectedMetric:String?
    @State private var query=""
    @State private var filter="Tutti"
    @State private var operation="Tutte"
    @State private var period=7
    @State private var exportError:String?
    @Environment(\.colorScheme) private var scheme
    private var version:String{Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.1.0"}
    private var locked:Bool{model.busy || !model.ready || model.updateMode}
    init(model:Model,updates:SoftwareUpdateController,login:LaunchAtLoginController,updatesConfigured:Bool,initialPage:LitePage = .overview){
        self.model=model;self.updates=updates;self.login=login;self.updatesConfigured=updatesConfigured;_page=State(initialValue:initialPage)
    }
    var body:some View {
        HStack(spacing:0){
            sidebar
            Divider()
            VStack(spacing:0){
                if page == .overview {toolbar;Divider()}
                ScrollView {
                    VStack(alignment:.leading,spacing:12){
                        Text(page.rawValue).font(.system(size:26,weight:.bold))
                        Text(page == .overview ? "Stato operativo della sincronizzazione.":page == .logs ? "Storico persistente delle verifiche e sincronizzazioni.":"Configurazione dell’automazione, della sicurezza e degli aggiornamenti.").foregroundStyle(.secondary)
                        switch page{case .overview:overview;case .logs:logs;case .settings:settingsPage}
                    }.padding(16).frame(maxWidth:.infinity,alignment:.topLeading)
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity).background(MacSyncColors.canvas(scheme))
        }.frame(minWidth:900,minHeight:660)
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
        .sheet(isPresented:Binding(get:{selectedMetric != nil},set:{if !$0{selectedMetric=nil}})){
            VStack(alignment:.leading,spacing:16){
                Text(selectedMetric ?? "Dettagli").font(.title2.bold())
                Text("Il riepilogo è disponibile. La registrazione dei percorsi di ogni singola operazione sarà integrata nel prossimo blocco funzionale; non vengono inventati elenchi di file.")
                HStack{Spacer();Button("Chiudi"){selectedMetric=nil}}
            }.padding(24).frame(width:520)
        }
        .alert("Esportazione",isPresented:Binding(get:{exportError != nil},set:{if !$0{exportError=nil}})){
            Button("OK"){exportError=nil}
        } message:{Text(exportError ?? "")}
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
            Button{model.start(audit:false)}label:{Label("Sincronizza ora",systemImage:"arrow.triangle.2.circlepath")}.buttonStyle(.borderedProminent).disabled(locked)
            Button{model.start(audit:true)}label:{Label("Verifica archivio",systemImage:"checkmark.shield")}.disabled(locked)
            if model.busy {Button("Interrompi"){model.stop()}}
            else {Button{model.togglePause()}label:{Label(model.paused ? "Riprendi":"Sospendi",systemImage:model.paused ? "play":"pause")}.disabled(!model.ready)}
            Spacer()
            let next=[model.nextAudit,model.nextSync].compactMap{$0}.min()
            Text("Prossimo: "+liteDate(next)).font(.caption.weight(.medium)).foregroundStyle(MacSyncColors.blue(scheme))
        }.padding(12).background(MacSyncColors.panel(scheme))
    }
    private var overview:some View {
        VStack(alignment:.leading,spacing:12){
            LitePanel("Ultima sincronizzazione",icon:"checkmark.circle"){
                HStack{
                    Text(model.lastCycle.map{liteDate($0.finished)+" · Durata "+liteDuration($0)} ?? "Nessuna sincronizzazione registrata").foregroundStyle(.secondary)
                    Spacer()
                    if let cycle=model.lastCycle {statusLabel(cycle.level)}
                }
                let c=model.lastCycle?.counts
                HStack(spacing:8){
                    metric("Nuovi",nil,"doc.badge.plus")
                    metric("Copiati",c?.copied,"doc.on.doc")
                    metric("Eliminati",c?.deleted,"trash")
                    metric("Rettificati",c?.renamed,"pencil")
                    metric("Saltati",c?.skipped,"forward.end")
                    metric("Cartelle",c?.directories,"folder.badge.plus")
                }
                Text("Dettagli dei file: integrazione funzionale in preparazione.").font(.caption).foregroundStyle(.secondary)
                Divider()
                HStack(spacing:18){
                    dateMetric("Ultima verifica archivio",model.lastAudit)
                    Divider().frame(height:38)
                    dateMetric("Prossima verifica archivio",model.nextAudit)
                }
                if model.busy {ProgressView().controlSize(.small)}
                Text(model.status).font(.caption).textSelection(.enabled).foregroundStyle(.secondary)
            }
            LitePanel("Cartelle",icon:"folder"){
                HStack{Text("\(model.settings.pairs.count) coppie configurate").foregroundStyle(.secondary);Spacer();Button{model.addPair()}label:{Label("Aggiungi coppia",systemImage:"plus")}}
                if model.settings.pairs.isEmpty{Text("Aggiungi una coppia di cartelle.").foregroundStyle(.secondary)}
                ForEach(model.settings.pairs){pair in
                    VStack(alignment:.leading,spacing:8){
                        HStack{
                            Text(pair.source.isEmpty ? "Nuova coppia":URL(fileURLWithPath:pair.source).lastPathComponent).font(.headline)
                            Spacer()
                            Button{remove=pair}label:{Image(systemName:"minus.circle").foregroundStyle(MacSyncColors.red(scheme))}.buttonStyle(.plain).help("Rimuovi coppia")
                        }
                        HStack(spacing:10){
                            LiteFolderZone(title:"Sorgente",path:pair.source,icon:"folder",choose:{model.choose(pair.id,source:true)},drop:{model.setFolder(pair.id,source:true,url:$0)})
                            Image(systemName:"arrow.right").font(.title3).foregroundStyle(MacSyncColors.blue(scheme))
                            LiteFolderZone(title:pair.destination.hasPrefix("/Volumes/") ? "Destinazione montata":"Destinazione",path:pair.destination,icon:"externaldrive",choose:{model.choose(pair.id,source:false)},drop:{model.setFolder(pair.id,source:false,url:$0)})
                        }
                    }.padding(10).background(MacSyncColors.inset(scheme),in:RoundedRectangle(cornerRadius:9))
                }
                Text("Usare radici separate e dedicate. Non avviare MacSync originale sulle stesse cartelle.").font(.caption).foregroundStyle(.secondary)
            }.disabled(locked)
        }
    }
    private func metric(_ label:String,_ count:Int?,_ symbol:String)->some View {
        Button{selectedMetric=label}label:{
            VStack(alignment:.leading,spacing:6){
                Image(systemName:symbol).font(.title3).foregroundStyle(MacSyncColors.blue(scheme))
                Text(count.map(String.init) ?? "—").font(.system(size:25,weight:.semibold)).monospacedDigit()
                HStack(spacing:3){Text(label).font(.caption);Spacer(minLength:0);Image(systemName:"chevron.right").font(.caption2)}
            }.padding(10).frame(maxWidth:.infinity,alignment:.leading)
                .background(MacSyncColors.inset(scheme),in:RoundedRectangle(cornerRadius:9))
                .overlay(RoundedRectangle(cornerRadius:9).strokeBorder(MacSyncColors.line(scheme),lineWidth:1))
        }.buttonStyle(.plain)
    }
    private func dateMetric(_ title:String,_ date:Date?)->some View{
        HStack{Image(systemName:"calendar").foregroundStyle(MacSyncColors.blue(scheme));VStack(alignment:.leading,spacing:4){Text(title).font(.caption).foregroundStyle(.secondary);Text(liteDate(date)).font(.subheadline.weight(.semibold))};Spacer()}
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
                        Text("Prossima: "+liteDate(model.nextSync)).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:.topLeading)
                    Divider()
                    VStack(alignment:.leading,spacing:10){
                        Toggle("Verifica automatica",isOn:$model.settings.auditEnabled)
                        HStack{Text("Ogni");Stepper("\(model.plan.auditDays) giorni",value:Binding(get:{model.plan.auditDays},set:{v in model.changePlan{$0.auditDays=v}}),in:1...365)}
                        timeEditor(audit:true)
                        Text("Prossima: "+liteDate(model.nextAudit)).font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth:.infinity,alignment:.topLeading)
                }
                Divider()
                Label("Se previste nello stesso giorno, la sincronizzazione attende la conclusione della verifica. Una verifica fallita sospende la sincronizzazione di quel giorno.",systemImage:"info.circle").font(.caption).foregroundStyle(.secondary)
            }.disabled(locked)
            LitePanel("Avvio e background",icon:"power"){
                Toggle("Avvia al login macOS",isOn:Binding(get:{login.enabled},set:{login.setEnabled($0)})).disabled(!login.isAvailable || locked)
                Text(login.statusMessage).font(.caption).foregroundStyle(.secondary)
                Button("Apri Elementi login in Impostazioni di Sistema"){login.openSystemSettings()}
                Divider()
                Toggle("Avvia in background",isOn:.constant(false)).disabled(true)
                Toggle("Ricollega automaticamente destinazioni SMB",isOn:.constant(false)).disabled(true)
                Text("Avvio nascosto e rimontaggio SMB: da integrare e collaudare prima della release.").font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment:.top,spacing:12){
                LitePanel("Sicurezza",icon:"checkmark.shield"){
                    Toggle("Cancellazioni speculari",isOn:Binding(get:{model.settings.mirror},set:{v in if v{confirmMirror=true}else{model.settings.mirror=false}}))
                    Toggle("Rettifica nomi incompatibili",isOn:Binding(get:{model.settings.rectify},set:{v in if v{confirmRename=true}else{model.settings.rectify=false}}))
                    Divider()
                    Text("Lo snapshot viene aggiornato ad ogni operazione confermata. La verifica archivio legge anche la destinazione.").font(.caption).foregroundStyle(.secondary)
                }.disabled(locked)
                LitePanel("Aggiornamenti",icon:"arrow.clockwise"){
                    Toggle("Verifica aggiornamenti automatica",isOn:Binding(get:{updates.automatic},set:{updates.setAutomatic($0)}))
                    Text("Versione installata: "+version).font(.caption).foregroundStyle(.secondary)
                    Text(updates.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    Button("Verifica aggiornamenti"){updates.check()}.disabled(updates.checking)
                    if updates.available != nil{Button("Aggiorna…"){updates.showAvailable()}}
                }.disabled(!updatesConfigured || locked)
            }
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
                    Picker("Operazione",selection:$operation){ForEach(["Tutte","Sincronizzazione","Verifica archivio"],id:\.self){Text($0).tag($0)}}.labelsHidden()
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
                        VStack(alignment:.leading,spacing:4){Text(r.kind).fontWeight(.semibold);Text(r.message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled);if let c=r.counts,r.kind=="Sincronizzazione"{Text("\(c.copied) copie · \(c.directories) cartelle · \(c.deleted) eliminati · \(c.renamed) rettificati · \(c.skipped) saltati").font(.caption)}}
                        Spacer()
                    }
                    Divider()
                }
                Text("\(filtered.count) eventi visualizzati · \(model.records.count) totali").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
    private func export(csv:Bool){
        let panel=NSSavePanel();panel.allowedContentTypes=[csv ? .commaSeparatedText:.plainText];panel.nameFieldStringValue="MacSync-Lite-log."+(csv ? "csv":"txt")
        panel.message="Il registro può contenere nomi e percorsi privati. Verificalo prima di condividerlo."
        guard panel.runModal() == .OK,let url=panel.url else{return}
        func quote(_ s:String)->String {
            // Prevent formula execution if the CSV is opened in a spreadsheet.
            let safe=s.first.map{"=+-@\t\r\n".contains($0)} == true ? "'"+s:s
            return "\""+safe.replacingOccurrences(of:"\"",with:"\"\"")+"\""
        }
        let rows=filtered.map{r in [liteDate(r.finished),r.level,r.kind,r.message].map{csv ? quote($0):$0}.joined(separator:csv ? ";":" — ")}
        do {try ((csv ? "Data e ora;Esito;Operazione;Messaggio\n":"")+rows.joined(separator:"\n")+"\n").write(to:url,atomically:true,encoding:.utf8)}
        catch{exportError=error.localizedDescription}
    }
}
@main @MainActor struct LiteApp:App {
    @StateObject private var model=Model()
    @StateObject private var updates=SoftwareUpdateController()
    @StateObject private var login=LaunchAtLoginController()
    private var updatesConfigured:Bool { Bundle.main.object(forInfoDictionaryKey:"MacSyncLiteProductionTrust") as? Bool == true }
    var body:some Scene {
        WindowGroup("MacSync-Lite"){
            Dashboard(model:model,updates:updates,login:login,updatesConfigured:updatesConfigured)
            .task {
                updates.onPrepareSignedUpdate={release in
                    model.prepareUpdate(release)
                    if model.updateMode {updates.stop()}
                }
                if updatesConfigured {updates.start()}
            }
        }
        .defaultSize(width:1180,height:820)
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
