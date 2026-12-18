import AppKit

let folder = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let pixels = size * scale
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let graphics = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        let ratio = CGFloat(pixels) / 1024
        graphics.cgContext.scaleBy(x: ratio, y: ratio)
        let tile = NSBezierPath(roundedRect: NSRect(x: 96, y: 96, width: 832, height: 832),
                                xRadius: 185, yRadius: 185)
        let top = NSColor(srgbRed: 0.48, green: 0.43, blue: 1, alpha: 1)
        let base = NSColor(srgbRed: 0.16, green: 0.09, blue: 0.62, alpha: 1)
        NSGradient(starting: top, ending: base)!.draw(in: tile, angle: -75)
        NSColor.white.setFill()
        for (i, length) in [146, 334, 510, 254, 392, 168].enumerated() {
            let bar = NSRect(x: 218 + 104 * i, y: 512 - length / 2, width: 68, height: length)
            NSBezierPath(roundedRect: bar, xRadius: 34, yRadius: 34).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let suffix = scale == 2 ? "@2x" : ""
        let path = folder.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        try bitmap.representation(using: .png, properties: [:])!.write(to: path)
    }
}
