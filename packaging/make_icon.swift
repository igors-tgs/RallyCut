// Draws the RallyCut app icon and writes AppIcon.icns next to this file.
// Run only when the design changes:  swift packaging/make_icon.swift
// Normal builds just copy packaging/AppIcon.icns into the app.
//
// The design follows the app's welcome screen: a flat blue volleyball with white
// seams on a white plate. It is our own drawing, because Apple does not allow
// SF Symbols (the ball on the welcome screen) in app icons.
import AppKit

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
}
let space = CGColorSpace(name: CGColorSpace.sRGB)!

/// Draws the icon at `px` pixels. All coordinates are for a 1024 canvas, y up.
func draw(_ px: Int) -> CGImage {
    let c = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let k = CGFloat(px) / 1024
    c.scaleBy(x: k, y: k)
    c.interpolationQuality = .high
    let small = px <= 64, tiny = px <= 32

    // Plate: 824 x 824 with continuous-looking corners, and a soft shadow.
    let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
    let shape = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12 * k), blur: 28 * k, color: rgb(0x000000, 0.35))
    c.addPath(shape); c.setFillColor(rgb(0xFFFFFF)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(shape); c.clip()
    c.drawLinearGradient(CGGradient(colorsSpace: space, colors: [rgb(0xFFFFFF), rgb(0xF1F4F9)] as CFArray, locations: [0, 1])!,
                         start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    c.restoreGState()

    // Ball: three curved seams meet at the center. Between each pair, one more seam
    // runs parallel to one of them, like the panels of a real volleyball.
    let R: CGFloat = small ? 326 : 304
    let seam: CGFloat = tiny ? 48 : small ? 36 : 31
    c.translateBy(x: 512, y: 512)
    c.addEllipse(in: CGRect(x: -R, y: -R, width: 2 * R, height: 2 * R)); c.clip()
    c.setFillColor(rgb(0x3478F6)); c.fill(CGRect(x: -R, y: -R, width: 2 * R, height: 2 * R))
    c.setStrokeColor(rgb(0xFFFFFF)); c.setLineWidth(seam); c.setLineCap(.round)
    let bend = CGPoint(x: R * 0.30, y: R * 0.50), tip = CGPoint(x: R * 0.18, y: R * 1.10)
    func turned(_ p: CGPoint, _ i: Int) -> CGPoint {
        p.applying(CGAffineTransform(rotationAngle: CGFloat(i) * 2 * .pi / 3 - 0.45))
    }
    for i in 0..<3 {
        for t in (tiny ? [0] : [0, 0.5]) as [CGFloat] {
            // Start at the center, or part of the way along the neighboring seam.
            let q = turned(CGPoint(x: 2 * t * (1 - t) * bend.x + t * t * tip.x, y: 2 * t * (1 - t) * bend.y + t * t * tip.y), i + 2)
            // The same curve, continued past the edge of the ball (the clip trims it).
            let x: CGFloat = 1.35
            let b = turned(CGPoint(x: x * bend.x, y: x * bend.y), i)
            let e = turned(CGPoint(x: 2 * x * (1 - x) * bend.x + x * x * tip.x, y: 2 * x * (1 - x) * bend.y + x * x * tip.y), i)
            c.move(to: q)
            c.addQuadCurve(to: CGPoint(x: q.x + e.x, y: q.y + e.y), control: CGPoint(x: q.x + b.x, y: q.y + b.y))
        }
    }
    c.strokePath()
    return c.makeImage()!
}

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
func png(_ px: Int, _ url: URL) throws {
    try NSBitmapImageRep(cgImage: draw(px)).representation(using: .png, properties: [:])!.write(to: url)
}
let set = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] {
    try png(s, set.appendingPathComponent("icon_\(s)x\(s).png"))
    try png(s * 2, set.appendingPathComponent("icon_\(s)x\(s)@2x.png"))
}
try png(1024, here.appendingPathComponent("AppIcon-1024.png"))
let p = try Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"),
                        arguments: ["-c", "icns", set.path, "-o", here.appendingPathComponent("AppIcon.icns").path])
p.waitUntilExit()
// Optional: --preview <folder> keeps the separate PNG sizes for a look.
if let i = CommandLine.arguments.firstIndex(of: "--preview"), i + 1 < CommandLine.arguments.count {
    let out = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    for s in [16, 32, 64, 128, 1024] { try png(s, out.appendingPathComponent("icon-\(s).png")) }
}
try FileManager.default.removeItem(at: set)
print(p.terminationStatus == 0 ? "Wrote AppIcon.icns and AppIcon-1024.png" : "iconutil failed")
exit(p.terminationStatus)
