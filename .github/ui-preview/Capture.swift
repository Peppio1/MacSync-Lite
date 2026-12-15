
/// CI-only native SwiftUI capture. This source is never in the distributed app.
@main @MainActor struct LiteNativeCapture {
    static func main() throws {
        guard let output=ProcessInfo.processInfo.environment["LITE_UI_CAPTURE_DIR"] else {
            throw LiteError.blocked("Missing capture directory")
        }
        let directory=URL(fileURLWithPath:output,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        _=NSApplication.shared
        try verifyStartup()
        let now=Date()
        let model=Model(previewOnly:true)
        let updates=SoftwareUpdateController(previewOnly:true)
        let updatesConfigured=true
        let login=LaunchAtLoginController(previewOnly:true)
        func content(_ page:LitePage)->some View {
            Dashboard(model:model,updates:updates,login:login,updatesConfigured:updatesConfigured,initialPage:page)
        }
        model.settings.pairs=[
            MirrorPair(source:"/Users/demo/Pictures/Foto_da_editare",destination:"/Volumes/Condivisione_Foto/Foto_da_editare"),
            MirrorPair(source:"/Users/demo/Pictures/Foto_caricate",destination:"/Volumes/Condivisione_Foto/Foto_caricate")
        ]
        model.sourceHealth=Dictionary(uniqueKeysWithValues:model.settings.pairs.map{($0.id,.ready)})
        model.destinationHealth=Dictionary(uniqueKeysWithValues:model.settings.pairs.map{($0.id,.ready)})
        model.settings.backgroundAtLogin=true;model.settings.reconnectSMB=true
        model.settings.calendarPlan=LiteCalendarPlan()
        model.settings.auditEnabled=true
        model.settings.syncEnabled=true
        model.settings.mirror=true
        model.settings.rectify=true
        // Render the actual shared-day schedule, independent of runner date.
        let calendar=Calendar.current
        let day=calendar.startOfDay(for:calendar.date(byAdding:.day,value:1,to:now)!)
        let audit=calendar.date(bySettingHour:12,minute:0,second:0,of:day)!
        let slot=calendar.date(bySettingHour:8,minute:0,second:0,of:day)!
        model.changePlan{$0.weekdays=Set(1...7);$0.syncHour=8;$0.auditHour=12}
        model.nextAudit=audit
        model.nextSync=slot
        var coordinated=LiteCoordinatedCycle(auditDue:audit,syncSlot:slot)
        model.settings.coordinatedCycle=coordinated
        guard model.coordinatedSyncLabel=="Dopo scansione destinazione",
              model.nextOperationLabel=="Scansione destinazione: "+liteDate(audit) else {
            throw LiteError.blocked("Incorrect scheduled audit label")
        }
        model.lastAudit=now.addingTimeInterval(-3600)
        model.lastSync=now
        var result=MirrorResult()
        result.sourceEntries=200000;result.destinationEntries=199987
        result.copied=34;result.newFiles=22;result.updatedFiles=12;result.createdDirectories=2;result.deleted=3;result.renamed=2;result.skippedUnstable=4
        model.archive=LiteArchiveSummary(pairs:model.settings.pairs,source:ArchiveTotals(files:9700,folders:115,bytes:150400000000),destination:ArchiveTotals(files:9700,folders:115,bytes:150400000000),sourceDate:now.addingTimeInterval(-3600),destinationDate:now.addingTimeInterval(-3540))
        model.result=result
        model.status="Sincronizzazione completata."
        let completed=LiteCycleRecord(kind:"Sincronizzazione",started:now.addingTimeInterval(-84),finished:now,level:"Completato",message:model.status,counts:LiteCounts(result))
        model.lastCycle=completed
        model.records=[completed,LiteCycleRecord(kind:"Verifica archivio",started:now.addingTimeInterval(-3660),finished:now.addingTimeInterval(-3600),level:"Completato",message:"Verifica completata. Snapshot aggiornato.",counts:nil),LiteCycleRecord(kind:"Sincronizzazione",started:now.addingTimeInterval(-7200),finished:now.addingTimeInterval(-7100),level:"Avviso",message:"Destinazione SMB temporaneamente non disponibile. Operazioni sospese.",counts:nil)]
        try render(content(.overview),name:"01-panoramica-chiaro",scheme:.light,width:1180,height:820,directory:directory)
        try render(content(.logs),name:"02-registro-chiaro",scheme:.light,width:1180,height:820,directory:directory)
        try render(content(.settings),name:"03-impostazioni-chiaro",scheme:.light,width:1180,height:820,directory:directory)
        guard coordinated.beginAudit(),coordinated.finishAudit(success:true) else{
            throw LiteError.blocked("Invalid coordinated fixture")
        }
        model.settings.coordinatedCycle=coordinated
        guard model.nextOperationLabel=="Sincronizzazione in attesa di connessioni" else{
            throw LiteError.blocked("Incorrect coordinated connection wait label")
        }
        model.settings.coordinatedCycle=nil
        print("LITE_COORDINATED_NATIVE_LABELS audit=true awaiting_connections=true")
        model.busy=true
        model.operationStarted=Date().addingTimeInterval(-92)
        model.progress=LiteProgress(phase:"Trasferimento file",path:"Foto_caricate/Samsung_A57/Display.psd",completed:34,total:50,bytes:2281600000,seconds:92)
        try render(content(.overview),name:"04-panoramica-sincronizzazione",scheme:.light,width:1180,height:820,directory:directory)
        model.progress=LiteProgress(phase:"Scansione destinazione",path:"Foto_caricate/Samsung_A57",completed:84520,seconds:138,scanning:true)
        try render(content(.overview),name:"05-panoramica-scansione",scheme:.light,width:1180,height:820,directory:directory)
        model.busy=false
        let item=LiteConfirmation(title:"Scansione destinazione",message:"Scansionare tutte le destinazioni e aggiornare lo snapshot e i dati cumulativi? Nessun file verrà copiato o eliminato. La prima scansione richiede anche i metadati delle sorgenti.",icon:"magnifyingglass",button:"Avvia scansione",destructive:false,action:{})
        try render(LiteConfirmationView(item:item,cancel:{},accept:{}),name:"06-conferma-scansione",scheme:.light,width:480,height:240,directory:directory)
        print("LITE_NATIVE_UI_CAPTURE six_png=true exact_production_views=true test_fixtures=true")
    }
    /// Exercise the real Model initializer and a second instance with the
    /// persisted settings/summary, not the preview-only initializer.
    private static func verifyStartup()throws {
        guard let path=ProcessInfo.processInfo.environment["LITE_UI_TEST_STATE"] else {
            throw LiteError.blocked("Missing disposable UI state")
        }
        let state=URL(fileURLWithPath:path,isDirectory:true)
        let base=state.deletingLastPathComponent()
        let source=base.appendingPathComponent("source")
        let target=base.appendingPathComponent("target")
        let fm=FileManager.default
        for directory in [state,source,target] {try fm.createDirectory(at:directory,withIntermediateDirectories:true)}
        let pair=MirrorPair(source:source.path,destination:target.path)
        let summary=LiteArchiveSummary(pairs:[pair],source:ArchiveTotals(files:42,folders:3,bytes:123456),destination:ArchiveTotals(files:41,folders:3,bytes:123000),sourceDate:Date(),destinationDate:Date())
        var config=Settings()
        config.pairs=[pair];config.calendarPlan=LiteCalendarPlan()
        config.expectedDestinations=[target.path:try DirectoryBinding.read(target)]
        config.auditEnabled=false;config.syncEnabled=false
        let data=try JSONEncoder().encode(config)
        let archiveData=try JSONEncoder().encode(summary)
        try data.write(to:state.appendingPathComponent("settings.json"))
        try archiveData.write(to:state.appendingPathComponent("archive-summary.json"))
        for _ in 0..<2 {
            do {
                let actual=Model()
                let deadline=Date().addingTimeInterval(10)
                while actual.probeInFlight && Date()<deadline {RunLoop.main.run(until:Date().addingTimeInterval(0.05))}
                guard actual.ready,!actual.probeInFlight,actual.settings.pairs==[pair],
                      actual.archive.source?.files==42,actual.archive.destination?.files==41,
                      actual.sourceHealth[pair.id] == .ready,actual.destinationHealth[pair.id] == .ready,
                      actual.canReset,
                      try Data(contentsOf:state.appendingPathComponent("settings.json"))==data,
                      try Data(contentsOf:state.appendingPathComponent("archive-summary.json"))==archiveData else {
                    throw LiteError.blocked("Startup settings, folder health or persisted totals not preserved: "+actual.status)
                }
            }
        }
        // Simulate reopening after a weekend with a persisted, missed
        // coordinated reservation and an old audit activity record.
        let now=Date(),calendar=Calendar.current
        guard let oldDay=calendar.date(byAdding:.day,value:-3,to:now) else{throw LiteError.blocked("Invalid startup date fixture")}
        var scheduled=config
        var plan=LiteCalendarPlan()
        plan.weekdays=Set(1...7);plan.auditDays=1
        scheduled.calendarPlan=plan
        scheduled.auditEnabled=true;scheduled.syncEnabled=true
        guard let old=plan.coordinatedCycle(auditDue:oldDay,consumed:nil,calendar:calendar) else{throw LiteError.blocked("Invalid old coordinated fixture")}
        scheduled.coordinatedCycle=old
        try JSONEncoder().encode(scheduled).write(to:state.appendingPathComponent("settings.json"))
        let activity=[LiteCycleRecord(kind:"Scansione destinazione automatica",started:oldDay,finished:oldDay,level:"Completato",message:"Fixture",counts:nil)]
        try JSONEncoder().encode(activity).write(to:state.appendingPathComponent("activity.json"))
        do {
            let actual=Model()
            let deadline=Date().addingTimeInterval(10)
            while actual.probeInFlight && Date()<deadline {RunLoop.main.run(until:Date().addingTimeInterval(0.05))}
            guard actual.ready,actual.settings.coordinatedCycle?.phase == .blocked,
                  actual.settings.lastAutomaticSyncSlot==old.syncSlot,
                  actual.nextAudit.map({$0>now}) == true,
                  actual.nextSync.map({$0>now}) == true,
                  !actual.busy else{throw LiteError.blocked("Missed automatic chain replayed during startup")}
        }
        print("LITE_V016_UI_NO_STARTUP_CATCHUP old_chain_blocked=true next_audit_future=true next_sync_future=true")
        // Exercise the scheduled factory reset at the actual startup boundary.
        // No app termination or launch helper is needed in this harness.
        try LiteFactoryReset.schedule(in:state,configuredPaths:[pair.source,pair.destination])
        let reset=Model()
        let deadline=Date().addingTimeInterval(10)
        while reset.probeInFlight && Date()<deadline {RunLoop.main.run(until:Date().addingTimeInterval(0.05))}
        guard reset.ready,reset.settings.pairs.isEmpty,reset.archive.pairs.isEmpty,
              fm.fileExists(atPath:source.path),fm.fileExists(atPath:target.path),
              !fm.fileExists(atPath:state.appendingPathComponent("factory-reset.pending").path) else{
            throw LiteError.blocked("Reset did not complete during startup")
        }
        print("LITE_V016_UI_STARTUP settings_preserved=true health_ready=true totals_preserved=true reset_on_launch=true")
    }

    private static func render<V:View>(_ content:V,name:String,scheme:ColorScheme,width:Int,height:Int,directory:URL)throws {
        let rect=NSRect(x:0,y:0,width:CGFloat(width),height:CGFloat(height))
        let canvas=content
            .frame(width:CGFloat(width),height:CGFloat(height))
            .background(Color(nsColor:.windowBackgroundColor))
            .environment(\.colorScheme,scheme)
            .environment(\.locale,Locale(identifier:"it_IT"))
            .allowsHitTesting(false)
        let host=NSHostingView(rootView:canvas)
        host.frame=rect
        guard let appearance=NSAppearance(named:scheme == .dark ? .darkAqua:.aqua) else {
            throw LiteError.blocked("Appearance unavailable")
        }
        let window=NSWindow(contentRect:rect,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.appearance=appearance
        host.appearance=appearance
        window.contentView=host
        defer {window.orderOut(nil);window.contentView=nil;window.close()}
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        RunLoop.main.run(until:Date().addingTimeInterval(0.35))
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard abs(host.bounds.width-CGFloat(width))<0.5,
              abs(host.bounds.height-CGFloat(height))<0.5,
              let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:width*2,pixelsHigh:height*2,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0) else {
            throw LiteError.blocked("Invalid capture dimensions "+name)
        }
        bitmap.size=rect.size
        host.cacheDisplay(in:host.bounds,to:bitmap)
        var minimum:CGFloat=1,maximum:CGFloat=0
        for y in stride(from:0,to:bitmap.pixelsHigh,by:12) {
            for x in stride(from:0,to:bitmap.pixelsWide,by:12) {
                guard let c=bitmap.colorAt(x:x,y:y)?.usingColorSpace(.deviceRGB) else{continue}
                let lum=(c.redComponent+c.greenComponent+c.blueComponent)/3
                minimum=min(minimum,lum);maximum=max(maximum,lum)
            }
        }
        guard maximum-minimum>0.15,
              let png=bitmap.representation(using:.png,properties:[:]) else {
            throw LiteError.blocked("Blank capture "+name)
        }
        try png.write(to:directory.appendingPathComponent(name+".png"),options:.atomic)
        print("Native SwiftUI capture: \(name) \(bitmap.pixelsWide)x\(bitmap.pixelsHigh)")
    }
}
