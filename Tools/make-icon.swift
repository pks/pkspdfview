// Renders the app icon at 1024×1024. Usage: swift Tools/make-icon.swift OUTPUT.png
import AppKit
import CoreGraphics

let size: CGFloat = 1024
let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let ctx = CGContext(data: nil, width: Int(size), height: Int(size), bitsPerComponent: 8, bytesPerRow: 0,
                    space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!

func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}

// macOS icon grid: 824×824 rounded square centered on a 1024 canvas.
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.35))
ctx.addPath(tilePath); ctx.setFillColor(color(0x2B3A9E)); ctx.fillPath()
ctx.restoreGState()

ctx.saveGState()
ctx.addPath(tilePath); ctx.clip()
let bg = CGGradient(colorsSpace: cs, colors: [color(0x5B7CFA), color(0x2A2F8F)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(bg, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
// soft top sheen
let sheen = CGGradient(colorsSpace: cs, colors: [color(0xFFFFFF, 0.18), color(0xFFFFFF, 0)] as CFArray, locations: [0, 1])!
ctx.drawLinearGradient(sheen, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 600), options: [])
ctx.restoreGState()

// Page with folded corner.
let page = CGRect(x: 262, y: 196, width: 500, height: 632)
let fold: CGFloat = 120
let pagePath = CGMutablePath()
pagePath.move(to: CGPoint(x: page.minX + 30, y: page.minY))
pagePath.addLine(to: CGPoint(x: page.maxX - 30, y: page.minY))
pagePath.addQuadCurve(to: CGPoint(x: page.maxX, y: page.minY + 30), control: CGPoint(x: page.maxX, y: page.minY))
pagePath.addLine(to: CGPoint(x: page.maxX, y: page.maxY - fold))
pagePath.addLine(to: CGPoint(x: page.maxX - fold, y: page.maxY))
pagePath.addLine(to: CGPoint(x: page.minX + 30, y: page.maxY))
pagePath.addQuadCurve(to: CGPoint(x: page.minX, y: page.maxY - 30), control: CGPoint(x: page.minX, y: page.maxY))
pagePath.addLine(to: CGPoint(x: page.minX, y: page.minY + 30))
pagePath.addQuadCurve(to: CGPoint(x: page.minX + 30, y: page.minY), control: CGPoint(x: page.minX, y: page.minY))
pagePath.closeSubpath()

ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: color(0x0B1040, 0.45))
ctx.addPath(pagePath); ctx.setFillColor(color(0xFFFFFF)); ctx.fillPath()
ctx.restoreGState()

// Fold flap.
let flap = CGMutablePath()
flap.move(to: CGPoint(x: page.maxX - fold, y: page.maxY))
flap.addLine(to: CGPoint(x: page.maxX - fold, y: page.maxY - fold + 18))
flap.addQuadCurve(to: CGPoint(x: page.maxX - fold + 18, y: page.maxY - fold), control: CGPoint(x: page.maxX - fold, y: page.maxY - fold))
flap.addLine(to: CGPoint(x: page.maxX, y: page.maxY - fold))
flap.closeSubpath()
ctx.addPath(flap); ctx.setFillColor(color(0xD9DEF0)); ctx.fillPath()

// Text lines (top to bottom).
let left = page.minX + 58
let lineH: CGFloat = 24
let widths: [CGFloat] = [250, 384, 384, 300, 384, 384, 340, 384, 220]
var y = page.maxY - 100
var lineRects: [CGRect] = []
for w in widths {
    lineRects.append(CGRect(x: left, y: y - lineH, width: w, height: lineH))
    y -= 56
}

// Yellow marker behind line 3, red SyncTeX box around line 7.
let mark = lineRects[2].insetBy(dx: -14, dy: -13)
ctx.addPath(CGPath(roundedRect: mark, cornerWidth: 8, cornerHeight: 8, transform: nil))
ctx.setFillColor(color(0xFFD43B)); ctx.fillPath()
let mark2 = CGRect(x: lineRects[3].minX - 14, y: lineRects[3].minY - 13, width: 200, height: lineH + 26)
ctx.addPath(CGPath(roundedRect: mark2, cornerWidth: 8, cornerHeight: 8, transform: nil))
ctx.setFillColor(color(0xFFD43B)); ctx.fillPath()

for (i, r) in lineRects.enumerated() {
    ctx.addPath(CGPath(roundedRect: r, cornerWidth: lineH / 2, cornerHeight: lineH / 2, transform: nil))
    ctx.setFillColor(i == 0 ? color(0x2A2F8F) : color(0x9AA3C7))
    ctx.fillPath()
}

let sync = lineRects[6].insetBy(dx: -16, dy: -15)
ctx.addPath(CGPath(roundedRect: sync, cornerWidth: 10, cornerHeight: 10, transform: nil))
ctx.setFillColor(color(0xFF3B30, 0.14)); ctx.fillPath()
ctx.addPath(CGPath(roundedRect: sync, cornerWidth: 10, cornerHeight: 10, transform: nil))
ctx.setStrokeColor(color(0xFF3B30)); ctx.setLineWidth(7); ctx.strokePath()

let image = ctx.makeImage()!
let rep = NSBitmapImageRep(cgImage: image)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
