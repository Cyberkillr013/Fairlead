// Draws docs/images/fairlead-social.png, the 1200 x 630 picture that link previews show, from the
// app's own icon and pictures. Run it again after Scripts/screenshots.py.
//
// Usage: swift Scripts/make-social-image.swift     in the project's folder
import AppKit

let width = 1200, height = 630
func load(_ path: String) -> NSImage {
    guard let image = NSImage(contentsOfFile: path) else { fatalError("\(path) can't be read") }
    return image
}
func color(_ hex: Int) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
}

// Without an alpha channel: some previews show transparent pixels as black.
guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { fatalError("No picture to draw in") }
context.interpolationQuality = .high
NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)

/// Places something by its distance from the top left corner.
func place(_ x: CGFloat, _ top: CGFloat, _ w: CGFloat, _ h: CGFloat) -> NSRect {
    NSRect(x: x, y: CGFloat(height) - top - h, width: w, height: h)
}

NSGradient(starting: color(0x0a1c2b), ending: color(0x24505f))!.draw(in: NSRect(x: 0, y: 0, width: width, height: height), angle: -60)

func window(_ path: String, x: CGFloat, top: CGFloat, width: CGFloat) {
    let image = load(path)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
    shadow.shadowBlurRadius = 30
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.set()
    image.draw(in: place(x, top, width, width * image.size.height / image.size.width))
    NSGraphicsContext.restoreGraphicsState()
}
// The RDP tabs of the window behind stay visible above the SSH session in front.
window("docs/images/main-dark.png", x: 548, top: 56, width: 860)
window("docs/images/folder-colors.png", x: 596, top: 132, width: 860)

func write(_ text: String, _ size: CGFloat, _ weight: NSFont.Weight, _ ink: NSColor, top: CGFloat) {
    let line = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: ink])
    guard 72 + line.size().width < 540 else { fatalError("\"\(text)\" runs into the windows") }
    line.draw(at: place(72, top, 0, line.size().height).origin)
}
load("Resources/icon.svg").draw(in: place(64, 118, 128, 128))
write("Fairlead", 88, .bold, .white, top: 262)
write("RDP + SSH for macOS", 40, .semibold, color(0x87d9e8), top: 378)
write("Free mRemoteNG alternative", 32, .medium, color(0xeaf2f4), top: 440)

let picture = NSBitmapImageRep(cgImage: context.makeImage()!)
try picture.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "docs/images/fairlead-social.png"))
print("docs/images/fairlead-social.png")
