import AppKit
// Draws AppIcon.iconset into the folder given as the first argument.
let out = URL(filePath: CommandLine.arguments[1])
for (pt, scale) in [16, 32, 128, 256, 512].flatMap({ [($0, 1), ($0, 2)] }) {
    let px = CGFloat(pt * scale)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(px), pixelsHigh: Int(px), bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let r = NSRect(x: px * 0.1, y: px * 0.1, width: px * 0.8, height: px * 0.8)
    let tile = NSBezierPath(roundedRect: r, xRadius: px * 0.18, yRadius: px * 0.18)
    NSColor(srgbRed: 0.07, green: 0.09, blue: 0.13, alpha: 1).setFill(); tile.fill()
    NSColor(srgbRed: 0.2, green: 0.25, blue: 0.33, alpha: 1).setStroke(); tile.lineWidth = max(1, px * 0.008); tile.stroke()
    let pts: [(CGFloat, CGFloat)] = [(0.2, 0.48), (0.35, 0.48), (0.43, 0.72), (0.54, 0.28), (0.62, 0.55), (0.67, 0.48), (0.8, 0.48)]
    let line = NSBezierPath()
    line.move(to: .init(x: pts[0].0 * px, y: pts[0].1 * px))
    pts.dropFirst().forEach { line.line(to: .init(x: $0.0 * px, y: $0.1 * px)) }
    line.lineWidth = px * 0.05; line.lineJoinStyle = .round; line.lineCapStyle = .round
    NSColor(srgbRed: 0.22, green: 0.78, blue: 0.9, alpha: 1).setStroke(); line.stroke()
    try rep.representation(using: .png, properties: [:])!.write(to: out.appending(path: "icon_\(pt)x\(pt)\(scale == 2 ? "@2x" : "").png"))
}
