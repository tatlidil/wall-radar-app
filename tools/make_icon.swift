#!/usr/bin/env swift
// Draws the app icon: a wall seen from above, a phone's three wavefronts reaching it, one moving point behind it.
// Usage: swift tools/make_icon.swift   (writes App/Assets.xcassets/AppIcon.appiconset/icon.png)
import AppKit

let side = 1024
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let out = root.appending(path: "App/Assets.xcassets/AppIcon.appiconset/icon.png")

func colour(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: 1) }
// Same values as RadarKit Theme.
let ink = colour(0.055, 0.067, 0.075), text = colour(0.925, 0.930, 0.910)
let calm = colour(0.420, 0.760, 0.690), motion = colour(1.000, 0.640, 0.250)

// No alpha channel: the App Store and iOS want an opaque icon.
let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
ctx.setFillColor(ink); ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))

// Wavefronts stop at the wall.
let wall = CGRect(x: 588, y: 150, width: 72, height: 724)
let source = CGPoint(x: 176, y: 512)
ctx.setStrokeColor(calm); ctx.setLineWidth(46); ctx.setLineCap(.round)
for r in [130.0, 232, 334] {
    ctx.addArc(center: source, radius: r, startAngle: -0.72, endAngle: 0.72, clockwise: false); ctx.strokePath()
}
ctx.setFillColor(calm); ctx.fillEllipse(in: CGRect(x: source.x - 44, y: source.y - 44, width: 88, height: 88))

ctx.setFillColor(text)
ctx.addPath(CGPath(roundedRect: wall, cornerWidth: 20, cornerHeight: 20, transform: nil)); ctx.fillPath()
ctx.setFillColor(motion); ctx.fillEllipse(in: CGRect(x: 724, y: 512 - 76, width: 152, height: 152))

let png = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
try png.write(to: out)
print("\(out.path) \(png.count) bytes")
