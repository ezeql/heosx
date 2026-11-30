// Draws the app icon, 1024 px, to the path given: `make icon` turns it into
// Icon/AppIcon.icns and the website's icon. Amber like the website, with a
// speaker of our own (SF Symbols may not be used in app icons).
import AppKit

let size = 1024.0
let amber = NSColor(srgbRed: 0.66, green: 0.33, blue: 0.04, alpha: 1)  // the site's #a8530a
let light = NSColor(srgbRed: 0.96, green: 0.69, blue: 0.29, alpha: 1)
let cone = NSColor(srgbRed: 0.80, green: 0.45, blue: 0.11, alpha: 1)

let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
    // The body on Apple's grid: 824 px with a 100 px margin, a soft shadow below.
    let body = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.shadowBlurRadius = 24
    shadow.shadowColor = .black.withAlphaComponent(0.3)
    shadow.set()
    amber.setFill()
    body.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: light, ending: amber)?.draw(in: body, angle: -90)

    // The speaker: a cabinet with a tweeter and a woofer.
    let center = NSPoint(x: 410, y: 512)
    NSColor.white.setFill()
    NSBezierPath(
        roundedRect: NSRect(x: center.x - 165, y: center.y - 235, width: 330, height: 470), xRadius: 64, yRadius: 64
    ).fill()
    func circle(_ x: Double, _ y: Double, _ r: Double, _ color: NSColor) {
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)).fill()
    }
    circle(center.x, center.y + 122, 46, cone)
    circle(center.x, center.y - 62, 112, cone)
    circle(center.x, center.y - 62, 42, .white)

    // Its sound, two waves to the right.
    for radius in [272.0, 362.0] {
        let wave = NSBezierPath()
        wave.appendArc(withCenter: center, radius: radius, startAngle: -31, endAngle: 31)
        wave.lineWidth = 44
        wave.lineCapStyle = .round
        NSColor.white.setStroke()
        wave.stroke()
    }
    return true
}

let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
image.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
NSGraphicsContext.restoreGraphicsState()
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(filePath: CommandLine.arguments[1]))
