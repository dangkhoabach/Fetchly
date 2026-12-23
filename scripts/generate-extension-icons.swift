// Renders the browser extension's icons, extension/static/icons, in the look of the app's icon:
// the grid of pieces of a download, where the pieces that have arrived draw the arrow.
//
// These are small pictures, so every edge sits on a whole pixel. 16 pixels cannot hold a grid
// of 5 by 5: there the arrow is drawn alone.
//
// Run once (or whenever the look changes):
//   swift scripts/generate-extension-icons.swift
import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments.first!).deletingLastPathComponent().deletingLastPathComponent()
let folder = root.appendingPathComponent("extension/static/icons")

/// The five rows of the grid: 1 is a piece that has arrived.
let pieces = ["00100", "00100", "11111", "01110", "00100"]

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func bar(_ x: Int, _ y: Int, _ width: Int, _ height: Int, _ radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// The tile in the app's colours, `margin` pixels in from the edge.
func drawTile(_ c: CGContext, pixels: Int, margin: Int) {
    let side = pixels - 2 * margin
    c.saveGState()
    c.addPath(bar(margin, margin, side, side, CGFloat(side) * 0.2245)); c.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color(0x2BAEF2), color(0x0369A1)] as CFArray, locations: nil)!
    c.drawLinearGradient(gradient, start: CGPoint(x: 0, y: margin), end: CGPoint(x: 0, y: pixels - margin), options: [])
    c.restoreGState()
}

func drawGrid(_ c: CGContext, pixels: Int, cell: Int, gap: Int) {
    let start = (pixels - 5 * cell - 4 * gap) / 2
    for (row, line) in pieces.enumerated() {
        for (column, piece) in line.enumerated() {
            c.setFillColor(color(0xFFFFFF, piece == "1" ? 1 : 0.34))
            c.addPath(bar(start + column * (cell + gap), start + row * (cell + gap), cell, cell, CGFloat(cell) * 0.25)); c.fillPath()
        }
    }
}

func drawArrow(_ c: CGContext) {
    c.setFillColor(color(0xFFFFFF))
    c.fill(CGRect(x: 6, y: 2, width: 4, height: 5))
    for row in 0..<6 { c.fill(CGRect(x: 2 + row, y: 7 + row, width: 12 - 2 * row, height: 1)) }
}

for pixels in [16, 32, 48, 128] {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    // y points down, as the numbers above are written.
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: 1, y: -1)
    // The stores ask for 16 clear pixels around the 128-pixel picture; a toolbar has no room to spare.
    drawTile(context, pixels: pixels, margin: pixels == 128 ? 16 : 0)
    switch pixels {
    case 16: drawArrow(context)
    case 32: drawGrid(context, pixels: pixels, cell: 4, gap: 1)
    case 48: drawGrid(context, pixels: pixels, cell: 6, gap: 1)
    default: drawGrid(context, pixels: pixels, cell: 10, gap: 2)
    }
    try rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("\(pixels).png"))
}
print("Wrote 4 icons to \(folder.path)")
