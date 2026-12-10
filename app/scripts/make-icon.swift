// Draw the app icon and write EzcapMac/AppIcon.icns.
//
//   swift scripts/make-icon.swift [preview.png]
//
// Every size in the iconset is rendered from the same vector drawing. The
// picture: red, green and blue light mixing to white (the card's colour and
// EDID settings) above a capture card with its HDMI and USB-C ports. Pass a
// path to also save a 1024 px preview.

import AppKit
import CoreGraphics

let navy = CGColor(srgbRed: 24 / 255, green: 34 / 255, blue: 64 / 255, alpha: 1)
let navyDark = CGColor(srgbRed: 9 / 255, green: 12 / 255, blue: 26 / 255, alpha: 1)
let graphite = CGColor(srgbRed: 70 / 255, green: 76 / 255, blue: 90 / 255, alpha: 1)
let graphiteDark = CGColor(srgbRed: 34 / 255, green: 37 / 255, blue: 45 / 255, alpha: 1)
let port = CGColor(srgbRed: 10 / 255, green: 11 / 255, blue: 14 / 255, alpha: 1)

func roundedRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
}

func fillGradient(_ ctx: CGContext, _ path: CGPath, top: CGColor, bottom: CGColor, from y0: CGFloat, to y1: CGFloat) {
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                              colors: [top, bottom] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 0, y: y0), end: CGPoint(x: 0, y: y1), options: [])
    ctx.restoreGState()
}

func fill(_ ctx: CGContext, _ path: CGPath, _ color: CGColor) {
    ctx.addPath(path)
    ctx.setFillColor(color)
    ctx.fillPath()
}

/// A disc of light: bright in the middle, fading at the edge.
func light(_ ctx: CGContext, center: CGPoint, radius: CGFloat, color: (CGFloat, CGFloat, CGFloat)) {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let colors = [CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 1),
                  CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 0.92),
                  CGColor(srgbRed: color.0, green: color.1, blue: color.2, alpha: 0)] as CFArray
    let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 0.88, 1])!
    ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius,
                           options: [])
}

/// Draw the icon on a 1024-unit canvas with a top-left origin.
func drawIcon(_ ctx: CGContext, pixels: Int) {
    let scale = CGFloat(pixels) / 1024
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)

    // Tile: an 824 pt rounded square in a 1024 pt canvas, with a soft shadow.
    let tile = roundedRect(100, 100, 824, 824, 185)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 28 * scale, color: CGColor(gray: 0, alpha: 0.35))
    fill(ctx, tile, navy)
    ctx.restoreGState()
    fillGradient(ctx, tile, top: navy, bottom: navyDark, from: 100, to: 924)

    // Red, green and blue light; where all three overlap it's white.
    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    ctx.setBlendMode(.plusLighter)
    let r: CGFloat = 165
    light(ctx, center: CGPoint(x: 512, y: 300), radius: r, color: (1, 0.18, 0.22))
    light(ctx, center: CGPoint(x: 430, y: 440), radius: r, color: (0.15, 0.9, 0.35))
    light(ctx, center: CGPoint(x: 594, y: 440), radius: r, color: (0.2, 0.45, 1))
    ctx.restoreGState()

    // The capture card, with a soft shadow.
    let card = roundedRect(214, 620, 596, 196, 46)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 24 * scale, color: CGColor(gray: 0, alpha: 0.5))
    fill(ctx, card, graphite)
    ctx.restoreGState()
    fillGradient(ctx, card, top: graphite, bottom: graphiteDark, from: 620, to: 816)
    // Top highlight.
    fill(ctx, roundedRect(238, 632, 548, 10, 5), CGColor(gray: 1, alpha: 0.12))

    // HDMI port: a trapezoid.
    let hdmi = CGMutablePath()
    hdmi.move(to: CGPoint(x: 276, y: 686))
    hdmi.addLine(to: CGPoint(x: 470, y: 686))
    hdmi.addLine(to: CGPoint(x: 470, y: 726))
    hdmi.addLine(to: CGPoint(x: 452, y: 752))
    hdmi.addLine(to: CGPoint(x: 294, y: 752))
    hdmi.addLine(to: CGPoint(x: 276, y: 726))
    hdmi.closeSubpath()
    fill(ctx, hdmi, port)
    fill(ctx, roundedRect(300, 706, 146, 16, 4), CGColor(gray: 0.32, alpha: 1))

    // USB-C port: a pill.
    fill(ctx, roundedRect(560, 694, 150, 52, 26), port)
    fill(ctx, roundedRect(586, 714, 98, 12, 6), CGColor(gray: 0.32, alpha: 1))

    // Status light.
    ctx.setFillColor(CGColor(srgbRed: 0.25, green: 0.95, blue: 0.55, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: 744, y: 708, width: 24, height: 24))
}

func render(_ pixels: Int) -> Data {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    drawIcon(ctx, pixels: pixels)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    return rep.representation(using: .png, properties: [:])!
}

let here = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try! render(size).write(to: iconset.appendingPathComponent("icon_\(size)x\(size).png"))
    try! render(size * 2).write(to: iconset.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
let output = here.appendingPathComponent("EzcapMac/AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try! iconutil.run()
iconutil.waitUntilExit()
print("Wrote \(output.path)")
if CommandLine.arguments.count > 1 {
    try! render(1024).write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
    print("Wrote \(CommandLine.arguments[1])")
}
