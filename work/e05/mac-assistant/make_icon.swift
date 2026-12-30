import AppKit

let output = CommandLine.arguments.dropFirst().first ?? "AppIcon-1024.png"
let size = NSSize(width: 1024, height: 1024)
let image = NSImage(size: size)
image.lockFocus()

NSGraphicsContext.current?.imageInterpolation = .high

let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.42)
shadow.shadowBlurRadius = 52
shadow.shadowOffset = NSSize(width: 0, height: -18)
shadow.set()

let tile = NSBezierPath(
    roundedRect: NSRect(x: 76, y: 76, width: 872, height: 872),
    xRadius: 206,
    yRadius: 206
)
NSGradient(colors: [
    NSColor(calibratedRed: 0.035, green: 0.16, blue: 0.18, alpha: 1),
    NSColor(calibratedRed: 0.025, green: 0.055, blue: 0.07, alpha: 1),
])!.draw(in: tile, angle: -68)

NSGraphicsContext.current?.saveGraphicsState()
tile.addClip()
let glow = NSGradient(colors: [
    NSColor(calibratedRed: 0.15, green: 0.90, blue: 0.76, alpha: 0.34),
    NSColor.clear,
])!
glow.draw(in: NSRect(x: -80, y: 410, width: 980, height: 760), relativeCenterPosition: NSPoint(x: 0.12, y: 0.12))
NSGraphicsContext.current?.restoreGraphicsState()

let deviceRect = NSRect(x: 350, y: 238, width: 324, height: 548)
let device = NSBezierPath(roundedRect: deviceRect, xRadius: 76, yRadius: 76)
NSColor(calibratedWhite: 0.93, alpha: 0.96).setFill()
device.fill()

let screen = NSBezierPath(
    roundedRect: NSRect(x: 389, y: 356, width: 246, height: 326),
    xRadius: 44,
    yRadius: 44
)
NSGradient(colors: [
    NSColor(calibratedRed: 0.04, green: 0.21, blue: 0.23, alpha: 1),
    NSColor(calibratedRed: 0.025, green: 0.09, blue: 0.11, alpha: 1),
])!.draw(in: screen, angle: -90)

let text = NSAttributedString(
    string: "E05",
    attributes: [
        .font: NSFont.systemFont(ofSize: 76, weight: .bold),
        .foregroundColor: NSColor(calibratedRed: 0.45, green: 1.0, blue: 0.86, alpha: 1),
        .kern: 3.0,
    ]
)
let textSize = text.size()
text.draw(at: NSPoint(x: 512 - textSize.width / 2, y: 479))

let button = NSBezierPath(ovalIn: NSRect(x: 484, y: 274, width: 56, height: 56))
NSColor(calibratedRed: 0.15, green: 0.72, blue: 0.60, alpha: 1).setFill()
button.fill()

let shieldPath = NSBezierPath()
shieldPath.move(to: NSPoint(x: 690, y: 438))
shieldPath.line(to: NSPoint(x: 790, y: 478))
shieldPath.line(to: NSPoint(x: 780, y: 600))
shieldPath.curve(
    to: NSPoint(x: 690, y: 688),
    controlPoint1: NSPoint(x: 772, y: 662),
    controlPoint2: NSPoint(x: 732, y: 682)
)
shieldPath.curve(
    to: NSPoint(x: 600, y: 600),
    controlPoint1: NSPoint(x: 648, y: 682),
    controlPoint2: NSPoint(x: 608, y: 662)
)
shieldPath.line(to: NSPoint(x: 590, y: 478))
shieldPath.close()
NSGradient(colors: [
    NSColor(calibratedRed: 0.26, green: 0.94, blue: 0.73, alpha: 1),
    NSColor(calibratedRed: 0.05, green: 0.53, blue: 0.47, alpha: 1),
])!.draw(in: shieldPath, angle: -70)

let check = NSBezierPath()
check.lineWidth = 26
check.lineCapStyle = .round
check.lineJoinStyle = .round
check.move(to: NSPoint(x: 650, y: 580))
check.line(to: NSPoint(x: 680, y: 550))
check.line(to: NSPoint(x: 736, y: 616))
NSColor.white.setStroke()
check.stroke()

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:]) else {
    fputs("Unable to render icon\n", stderr)
    exit(1)
}
try png.write(to: URL(fileURLWithPath: output))
