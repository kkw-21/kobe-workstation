import AppKit
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
func draw(size:Int) -> Data {
    let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:size,pixelsHigh:size,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
    NSGraphicsContext.saveGraphicsState()
    let context=NSGraphicsContext(bitmapImageRep:bitmap)!
    NSGraphicsContext.current=context
    context.cgContext.scaleBy(x:CGFloat(size)/1024,y:CGFloat(size)/1024)
    let box=NSBezierPath(roundedRect:NSRect(x:60,y:60,width:904,height:904),xRadius:208,yRadius:208)
    NSGradient(starting:NSColor(srgbRed:0.09,green:0.32,blue:0.33,alpha:1),ending:NSColor(srgbRed:0.025,green:0.105,blue:0.15,alpha:1))!.draw(in:box,angle:-63)
    let trim=NSColor(srgbRed:0.6,green:0.90,blue:0.82,alpha:1)
    let frame=NSBezierPath(roundedRect:NSRect(x:197,y:293,width:630,height:449),xRadius:62,yRadius:62)
    trim.setStroke();frame.lineWidth=27;frame.stroke()
    let prompt=NSBezierPath()
    prompt.move(to:NSPoint(x:302,y:600));prompt.line(to:NSPoint(x:388,y:516));prompt.line(to:NSPoint(x:302,y:432))
    prompt.lineWidth=40;prompt.lineJoinStyle = .round;prompt.lineCapStyle = .round;NSColor.white.setStroke();prompt.stroke()
    for (index,p) in [NSPoint(x:486,y:455),NSPoint(x:589,y:455),NSPoint(x:692,y:455)].enumerated() {
        (index == 0 ? NSColor.white : trim.withAlphaComponent(index == 1 ? 0.9 : 0.48)).setFill()
        NSBezierPath(roundedRect:NSRect(x:p.x-32,y:p.y-17,width:64,height:34),xRadius:15,yRadius:15).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using:.png,properties:[:])!
}
for points in [16,32,128,256,512] {
    for scale in [1,2] {
        let name="icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
        try draw(size:points*scale).write(to:folder.appendingPathComponent(name))
    }
}
