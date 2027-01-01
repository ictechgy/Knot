// SPDX-License-Identifier: GPL-3.0-only
// Source geometry for Knot's interlocking twin-link studio mark. No app, UI or user data is opened.
import Foundation
import CoreGraphics
import ImageIO

guard CommandLine.arguments.count == 2 else { fatalError("Expected an output directory") }
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

let size = 1024
let canvas = CGRect(x: 0, y: 0, width: size, height: size)
guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                          bytesPerRow: size * 4, space: space,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    fatalError("Could not create the icon canvas")
}

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}

func linearGradient(_ colors: [CGColor], _ locations: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locations)!
}

ctx.translateBy(x: 0, y: CGFloat(size))
ctx.scaleBy(x: 1, y: -1)
ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)

// 1. Deep obsidian-sapphire squircle tile with studio lighting bloom & specular glass rim
let tile = CGPath(roundedRect: canvas, cornerWidth: 232, cornerHeight: 232, transform: nil)
ctx.saveGState()
ctx.addPath(tile)
ctx.clip()

let bgGrad = linearGradient([rgba(11, 13, 20), rgba(18, 24, 42), rgba(13, 17, 30)], [0, 0.55, 1])
ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 160, y: 0), end: CGPoint(x: 860, y: 1024), options: [])

let topBloom = linearGradient([rgba(59, 130, 246, 0.34), rgba(59, 130, 246, 0)], [0, 1])
ctx.drawRadialGradient(topBloom, startCenter: CGPoint(x: 220, y: 180), startRadius: 0,
                       endCenter: CGPoint(x: 220, y: 180), endRadius: 640, options: [])

let tealBloom = linearGradient([rgba(99, 102, 241, 0.38), rgba(99, 102, 241, 0)], [0, 1])
ctx.drawRadialGradient(tealBloom, startCenter: CGPoint(x: 820, y: 850), startRadius: 0,
                       endCenter: CGPoint(x: 820, y: 850), endRadius: 620, options: [])

// Subtle crisp inner glass rim
let rimRect = canvas.insetBy(dx: 5, dy: 5)
let rimPath = CGPath(roundedRect: rimRect, cornerWidth: 227, cornerHeight: 227, transform: nil)
ctx.addPath(rimPath)
ctx.setStrokeColor(rgba(255, 255, 255, 0.14))
ctx.setLineWidth(10)
ctx.strokePath()
ctx.restoreGState()

// 2. Sculptural interlocking twin-display frames (crisp white-silver + luminous cyan-teal)
// Left-top frame (Mac) and right-bottom frame (Windows) interlock smoothly with true 3D crossing shadow.
let frameA = CGPath(roundedRect: CGRect(x: 200, y: 214, width: 410, height: 360), cornerWidth: 108, cornerHeight: 108, transform: nil)
let frameB = CGPath(roundedRect: CGRect(x: 414, y: 450, width: 410, height: 360), cornerWidth: 108, cornerHeight: 108, transform: nil)
let strokeW: CGFloat = 80

func strokeFrameWithGradient(_ path: CGPath, _ grad: CGGradient, start: CGPoint, end: CGPoint, shadow: Bool) {
    ctx.saveGState()
    if shadow {
        ctx.setShadow(offset: CGSize(width: 0, height: 18), blur: 36, color: rgba(4, 10, 22, 0.52))
    }
    let stroked = path.copy(strokingWithWidth: strokeW, lineCap: .round, lineJoin: .round, miterLimit: 10)
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.addPath(stroked)
    ctx.clip()
    ctx.drawLinearGradient(grad, start: start, end: end, options: [])
    ctx.endTransparencyLayer()
    ctx.restoreGState()
}

let whiteGrad = linearGradient([rgba(255, 255, 255), rgba(235, 240, 248), rgba(203, 213, 232)], [0, 0.62, 1])
let tealGrad = linearGradient([rgba(96, 165, 250), rgba(59, 130, 246), rgba(99, 102, 241)], [0, 0.50, 1])

// Soft center ambient link glow behind intersection
ctx.saveGState()
ctx.addPath(tile)
ctx.clip()
let coreGlow = linearGradient([rgba(96, 165, 250, 0.26), rgba(96, 165, 250, 0)], [0, 1])
ctx.drawRadialGradient(coreGlow, startCenter: CGPoint(x: 512, y: 512), startRadius: 0,
                       endCenter: CGPoint(x: 512, y: 512), endRadius: 240, options: [])
ctx.restoreGState()

// Pass 1: Draw full Mac frame (white-silver)
strokeFrameWithGradient(frameA, whiteGrad, start: CGPoint(x: 200, y: 214), end: CGPoint(x: 610, y: 574), shadow: true)

// Pass 2: Draw full Windows frame (teal-cyan) crossing over Mac frame at both intersections
strokeFrameWithGradient(frameB, tealGrad, start: CGPoint(x: 414, y: 450), end: CGPoint(x: 824, y: 810), shadow: true)

// Pass 3: Re-weave upper-right crossing cleanly: first cast soft shadow onto teal bar ONLY, then paint white over!
let tealStroked = frameB.copy(strokingWithWidth: strokeW, lineCap: .round, lineJoin: .round, miterLimit: 10)
let weaveClip = CGRect(x: 520, y: 310, width: 175, height: 220)
ctx.saveGState()
ctx.addRect(weaveClip)
ctx.clip()
ctx.addPath(tealStroked)
ctx.clip()
ctx.setShadow(offset: CGSize(width: 0, height: 8), blur: 22, color: rgba(4, 10, 22, 0.72))
strokeFrameWithGradient(frameA, whiteGrad, start: CGPoint(x: 200, y: 214), end: CGPoint(x: 610, y: 574), shadow: false)
ctx.restoreGState()

ctx.saveGState()
ctx.addRect(weaveClip)
ctx.clip()
strokeFrameWithGradient(frameA, whiteGrad, start: CGPoint(x: 200, y: 214), end: CGPoint(x: 610, y: 574), shadow: false)
ctx.restoreGState()

guard let image = ctx.makeImage(),
      let destination = CGImageDestinationCreateWithURL(output.appendingPathComponent("knot.png") as CFURL,
                                                        "public.png" as CFString, 1, nil) else {
    fatalError("Could not create the PNG destination")
}
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fatalError("Could not write the PNG") }

let svg = """
<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024" role="img" aria-labelledby="title description">
  <title id="title">Knot</title>
  <desc id="description">Two interlocking frosted-white and electric-cobalt rounded display frames on a deep obsidian-indigo tile.</desc>
  <defs>
    <linearGradient id="bg" x1="16%" y1="0%" x2="84%" y2="100%">
      <stop offset="0%" stop-color="#0b0d14"/>
      <stop offset="55%" stop-color="#12182a"/>
      <stop offset="100%" stop-color="#0d111e"/>
    </linearGradient>
    <radialGradient id="topBloom" cx="22%" cy="18%" r="62%">
      <stop offset="0%" stop-color="#3b82f6" stop-opacity="0.34"/>
      <stop offset="100%" stop-color="#3b82f6" stop-opacity="0"/>
    </radialGradient>
    <radialGradient id="tealBloom" cx="80%" cy="83%" r="60%">
      <stop offset="0%" stop-color="#6366f1" stop-opacity="0.38"/>
      <stop offset="100%" stop-color="#6366f1" stop-opacity="0"/>
    </radialGradient>
    <linearGradient id="whiteFrame" x1="200" y1="214" x2="610" y2="574" gradientUnits="userSpaceOnUse">
      <stop offset="0%" stop-color="#ffffff"/>
      <stop offset="62%" stop-color="#ebf0f8"/>
      <stop offset="100%" stop-color="#cbd5e8"/>
    </linearGradient>
    <linearGradient id="tealFrame" x1="414" y1="450" x2="824" y2="810" gradientUnits="userSpaceOnUse">
      <stop offset="0%" stop-color="#60a5fa"/>
      <stop offset="50%" stop-color="#3b82f6"/>
      <stop offset="100%" stop-color="#6366f1"/>
    </linearGradient>
    <clipPath id="weave">
      <rect x="500" y="340" width="220" height="220"/>
    </clipPath>
    <filter id="drop" x="-20%" y="-20%" width="140%" height="140%">
      <feDropShadow dx="0" dy="14" stdDeviation="16" flood-color="#040a16" flood-opacity="0.55"/>
    </filter>
  </defs>
  <rect width="1024" height="1024" rx="232" fill="url(#bg)"/>
  <rect width="1024" height="1024" rx="232" fill="url(#topBloom)"/>
  <rect width="1024" height="1024" rx="232" fill="url(#tealBloom)"/>
  <rect x="5" y="5" width="1014" height="1014" rx="227" fill="none" stroke="#ffffff" stroke-opacity="0.14" stroke-width="10"/>
  <rect x="200" y="214" width="410" height="360" rx="108" fill="none" stroke="url(#whiteFrame)" stroke-width="80" stroke-linejoin="round" filter="url(#drop)"/>
  <rect x="414" y="450" width="410" height="360" rx="108" fill="none" stroke="url(#tealFrame)" stroke-width="80" stroke-linejoin="round" filter="url(#drop)"/>
  <rect x="200" y="214" width="410" height="360" rx="108" fill="none" stroke="url(#whiteFrame)" stroke-width="80" stroke-linejoin="round" clip-path="url(#weave)" filter="url(#drop)"/>
</svg>
"""
try svg.write(to: output.appendingPathComponent("knot.svg"), atomically: true, encoding: .utf8)
