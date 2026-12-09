import AppKit
import Foundation
let folder=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
for size in [16,32,128,256,512] {
    for scale in [1,2] {
        let pixels=size*scale
        let image=NSImage(size:NSSize(width:pixels,height:pixels),flipped:false){rect in
            let p=CGFloat(pixels)
            let base=NSBezierPath(roundedRect:rect.insetBy(dx:p*0.055,dy:p*0.055),xRadius:p*0.21,yRadius:p*0.21)
            NSColor(calibratedRed:0.09,green:0.22,blue:0.38,alpha:1).setFill();base.fill()
            let symbol=NSImage(systemSymbolName:"arrow.triangle.2.circlepath",accessibilityDescription:nil)!
                .withSymbolConfiguration(.init(pointSize:p*0.56,weight:.semibold))!
            symbol.lockFocus()
            NSColor.white.set()
            NSRect(origin:.zero,size:symbol.size).fill(using:.sourceAtop)
            symbol.unlockFocus()
            symbol.draw(in:NSRect(x:p*0.20,y:p*0.24,width:p*0.60,height:p*0.60))
            NSColor(calibratedRed:0.29,green:0.9,blue:0.76,alpha:1).setFill()
            NSBezierPath(roundedRect:NSRect(x:p*0.31,y:p*0.15,width:p*0.38,height:p*0.11),xRadius:p*0.055,yRadius:p*0.055).fill()
            return true
        }
        guard let tiff=image.tiffRepresentation,let rep=NSBitmapImageRep(data:tiff),let png=rep.representation(using:.png,properties:[:]) else{fatalError("Icon rendering failed")}
        try png.write(to:folder.appendingPathComponent("icon_\(size)x\(size)"+(scale==2 ? "@2x":"")+".png"))
    }
}
