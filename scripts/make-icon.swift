// Renders the app icon into an .iconset folder: swift make-icon.swift <out.iconset>
import AppKit

let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let inset = s * 0.1
    let rect = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let bg = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(colors: [NSColor(calibratedRed: 0.36, green: 0.42, blue: 1.0, alpha: 1),
                        NSColor(calibratedRed: 0.62, green: 0.30, blue: 0.95, alpha: 1)])!.draw(in: bg, angle: -60)
    // Three stacked "windows"
    let w = rect.width * 0.46, h = rect.height * 0.34
    for i in 0..<3 {
        let f = CGFloat(i)
        let r = NSRect(x: rect.midX - w / 2 - rect.width * 0.17 + f * rect.width * 0.17,
                       y: rect.midY - h / 2 + rect.height * 0.12 - f * rect.height * 0.12, width: w, height: h)
        let p = NSBezierPath(roundedRect: r, xRadius: w * 0.12, yRadius: w * 0.12)
        NSColor.white.withAlphaComponent(0.45 + 0.27 * f).setFill()
        p.fill()
        if i == 2 {
            NSColor.white.setStroke(); p.lineWidth = max(1, s * 0.012); p.stroke()
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
