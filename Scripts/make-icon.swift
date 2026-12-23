// Draws the Fairlead icon (lines running through a ring) into an .iconset folder.
import AppKit

let out = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    c.scaleBy(x: CGFloat(px) / 1024, y: CGFloat(px) / 1024)
    let teal = CGColor(srgbRed: 0.06, green: 0.45, blue: 0.54, alpha: 1), deep = CGColor(srgbRed: 0.03, green: 0.29, blue: 0.37, alpha: 1)
    c.saveGState()
    c.addPath(CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil))
    c.clip()
    c.drawLinearGradient(CGGradient(colorsSpace: nil, colors: [teal, deep] as CFArray, locations: nil)!,
                         start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    // The artwork is laid out on a 120-unit square, y down.
    c.translateBy(x: 82, y: 942); c.scaleBy(x: 7.1667, y: -7.1667)
    let line = CGColor(srgbRed: 0.75, green: 0.92, blue: 0.95, alpha: 1)
    c.setLineCap(.round)
    func stroke(_ color: CGColor, _ width: CGFloat, _ build: (CGMutablePath) -> Void) {
        let p = CGMutablePath(); build(p)
        c.setStrokeColor(color); c.setLineWidth(width); c.addPath(p); c.strokePath()
    }
    stroke(line, 6) { p in
        p.move(to: CGPoint(x: 104, y: 28)); p.addCurve(to: CGPoint(x: 58, y: 60), control1: CGPoint(x: 84, y: 30), control2: CGPoint(x: 72, y: 46))
        p.move(to: CGPoint(x: 108, y: 60)); p.addLine(to: CGPoint(x: 58, y: 60))
        p.move(to: CGPoint(x: 104, y: 92)); p.addCurve(to: CGPoint(x: 58, y: 60), control1: CGPoint(x: 84, y: 90), control2: CGPoint(x: 72, y: 74))
    }
    stroke(.white, 10) { $0.addEllipse(in: CGRect(x: 37, y: 27, width: 38, height: 66)) }
    stroke(line, 10) { p in p.move(to: CGPoint(x: 14, y: 60)); p.addLine(to: CGPoint(x: 58, y: 60)) }
    c.restoreGState()
    return rep.representation(using: .png, properties: [:])!
}

for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: out.appendingPathComponent("icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: out.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
