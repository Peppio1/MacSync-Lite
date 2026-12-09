
/// CI-only native SwiftUI capture. This source is never in the distributed app.
@main @MainActor struct LiteNativeCapture {
    static func main() throws {
        guard let output=ProcessInfo.processInfo.environment["LITE_UI_CAPTURE_DIR"] else {
            throw LiteError.blocked("Missing capture directory")
        }
        let directory=URL(fileURLWithPath:output,isDirectory:true)
        try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
        _=NSApplication.shared
        let now=Date(timeIntervalSince1970:1796839800)
        let model=Model(previewOnly:true)
        let updates=SoftwareUpdateController(previewOnly:true)
        let updatesConfigured=true
        func content()->some View {
            // ACTUAL_WINDOW_CONTENT
        }
        try render(content(),name:"01-primo-avvio-chiaro",scheme:.light,width:940,height:790,directory:directory)
        try render(content(),name:"02-primo-avvio-scuro",scheme:.dark,width:940,height:790,directory:directory)
        model.settings.pairs=[
            MirrorPair(source:"/Users/demo/Pictures/Foto_da_editare",destination:"/Volumes/Condivisione_Foto/Foto_da_editare"),
            MirrorPair(source:"/Users/demo/Pictures/Foto_caricate",destination:"/Volumes/Condivisione_Foto/Foto_caricate")
        ]
        model.settings.auditEnabled=true
        model.settings.syncEnabled=true
        model.settings.mirror=true
        model.settings.rectify=true
        model.nextAudit=now.addingTimeInterval(86400*5)
        model.nextSync=now.addingTimeInterval(300)
        model.lastAudit=now.addingTimeInterval(-3600)
        model.lastSync=now
        var result=MirrorResult()
        result.sourceEntries=200000
        result.destinationEntries=199987
        result.copied=25
        result.createdDirectories=2
        result.deleted=3
        result.renamed=1
        model.result=result
        model.status="Sincronizzazione completata."
        model.log=["9 dic 2026, 18:10:00 — Sincronizzazione completata.","9 dic 2026, 17:10:00 — Verifica completata. Snapshot aggiornato."]
        try render(content(),name:"03-configurato-chiaro",scheme:.light,width:1180,height:1080,directory:directory)
        try render(content(),name:"04-configurato-scuro",scheme:.dark,width:1180,height:1080,directory:directory)
        try render(content(),name:"05-finestra-compatta",scheme:.light,width:820,height:660,directory:directory)
        model.busy=true
        model.result=nil
        model.status="Sincronizzazione in corso…"
        try render(content(),name:"06-sincronizzazione-in-corso",scheme:.light,width:1180,height:1080,directory:directory)
        print("LITE_NATIVE_UI_CAPTURE six_png=true exact_production_views=true test_fixtures=true")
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
