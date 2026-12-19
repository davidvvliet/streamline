// Draws the Streamline app icon: swift tools/icon.swift <output.png>
import AppKit

let size: CGFloat = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// Dark tile on the standard macOS icon grid.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let shape = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)
ctx.addPath(shape)
ctx.setFillColor(CGColor(red: 0.055, green: 0.058, blue: 0.055, alpha: 1))
ctx.fillPath()

// Faint isometric grid, clipped to the tile.
ctx.saveGState()
ctx.addPath(shape)
ctx.clip()
ctx.setStrokeColor(CGColor(red: 0.13, green: 0.135, blue: 0.13, alpha: 1))
ctx.setLineWidth(3)
let slope = tan(CGFloat.pi / 6)
for k in stride(from: -2000, through: 2000, by: 103) {
    let k = CGFloat(k)
    ctx.move(to: CGPoint(x: 0, y: 512 + k - 512 * slope))
    ctx.addLine(to: CGPoint(x: size, y: 512 + k + 512 * slope))
    ctx.move(to: CGPoint(x: 0, y: 512 + k + 512 * slope))
    ctx.addLine(to: CGPoint(x: size, y: 512 + k - 512 * slope))
}
ctx.strokePath()
ctx.restoreGState()

// Hairline border.
ctx.addPath(CGPath(roundedRect: tile.insetBy(dx: 3, dy: 3), cornerWidth: 183, cornerHeight: 183, transform: nil))
ctx.setStrokeColor(CGColor(red: 0.24, green: 0.245, blue: 0.24, alpha: 1))
ctx.setLineWidth(6)
ctx.strokePath()

// Asterisk: three strokes along the isometric axes.
ctx.setStrokeColor(CGColor(red: 0.44, green: 0.75, blue: 0.46, alpha: 1))
ctx.setLineWidth(40)
ctx.setLineCap(.butt)
let radius: CGFloat = 215
for angle in [CGFloat.pi / 2, CGFloat.pi / 6, CGFloat.pi * 5 / 6] {
    ctx.move(to: CGPoint(x: 512 - cos(angle) * radius, y: 512 - sin(angle) * radius))
    ctx.addLine(to: CGPoint(x: 512 + cos(angle) * radius, y: 512 + sin(angle) * radius))
}
ctx.strokePath()

try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
