import Cocoa

let dir = CommandLine.arguments[1]
let pairs: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in pairs {
    let s = CGFloat(px)
    let img = NSImage(size: NSSize(width: s, height: s), flipped: false) { r in
        let inset = s * 0.02
        let rr = r.insetBy(dx: inset, dy: inset)
        let cr = s * 0.22
        let p = NSBezierPath(roundedRect: rr, xRadius: cr, yRadius: cr)
        NSGradient(colors: [
            NSColor(red: 0.06, green: 0.06, blue: 0.12, alpha: 1),
            NSColor(red: 0.12, green: 0.10, blue: 0.22, alpha: 1),
        ])!.draw(in: p, angle: -45)
        NSColor.white.withAlphaComponent(0.12).setStroke()
        p.lineWidth = max(1, s * 0.008)
        p.stroke()
        let cy = s / 2, th = s * 0.34
        let tw = th * 0.866
        let leftX = s / 2 - tw / 3
        let rightX = s / 2 + 2 * tw / 3
        let tri = NSBezierPath()
        tri.move(to: NSPoint(x: leftX, y: cy + th / 2))
        tri.line(to: NSPoint(x: leftX, y: cy - th / 2))
        tri.line(to: NSPoint(x: rightX, y: cy))
        tri.close()
        NSColor.white.withAlphaComponent(0.9).setFill()
        tri.fill()
        return true
    }
    let tiff = img.tiffRepresentation!
    let bmp = NSBitmapImageRep(data: tiff)!
    let png = bmp.representation(using: .png, properties: [:])!
    try! png.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
}
