// SPDX-License-Identifier: GPL-3.0-only
// Source geometry for Knot's single-loop vermilion ribbon mark (Concept A). No app, UI or user data is opened.
import Foundation
import CoreGraphics
import ImageIO

guard CommandLine.arguments.count == 2 || (CommandLine.arguments.count == 3 && CommandLine.arguments[2] == "--small") else {
    fatalError("Expected an output directory and optional --small flag")
}
let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let smallOptical = CommandLine.arguments.count == 3
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)

let size = 1024
guard let space = CGColorSpace(name: CGColorSpace.sRGB),
      let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                          bytesPerRow: size * 4, space: space,
                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
    fatalError("Could not create the icon canvas")
}

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a)
}
func grad(_ colors: [CGColor], _ locs: [CGFloat]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: colors as CFArray, locations: locs)!
}

// Apple continuous superellipse squircle (1024x1024)
func makeTilePath() -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 351.6, y: 0))
    p.addLine(to: CGPoint(x: 672.4, y: 0))
    p.addCurve(to: CGPoint(x: 878.8, y: 17.2), control1: CGPoint(x: 773.6, y: 0), control2: CGPoint(x: 824.3, y: 0))
    p.addCurve(to: CGPoint(x: 1006.8, y: 145.2), control1: CGPoint(x: 938.3, y: 38.9), control2: CGPoint(x: 985.1, y: 85.7))
    p.addCurve(to: CGPoint(x: 1024, y: 351.6), control1: CGPoint(x: 1024, y: 199.7), control2: CGPoint(x: 1024, y: 250.4))
    p.addLine(to: CGPoint(x: 1024, y: 672.4))
    p.addCurve(to: CGPoint(x: 1006.8, y: 878.8), control1: CGPoint(x: 1024, y: 773.6), control2: CGPoint(x: 1024, y: 824.3))
    p.addCurve(to: CGPoint(x: 878.8, y: 1006.8), control1: CGPoint(x: 985.1, y: 938.3), control2: CGPoint(x: 938.3, y: 985.1))
    p.addCurve(to: CGPoint(x: 672.4, y: 1024), control1: CGPoint(x: 824.3, y: 1024), control2: CGPoint(x: 773.6, y: 1024))
    p.addLine(to: CGPoint(x: 351.6, y: 1024))
    p.addCurve(to: CGPoint(x: 145.2, y: 1006.8), control1: CGPoint(x: 250.4, y: 1024), control2: CGPoint(x: 199.7, y: 1024))
    p.addCurve(to: CGPoint(x: 17.2, y: 878.8), control1: CGPoint(x: 85.7, y: 985.1), control2: CGPoint(x: 38.9, y: 938.3))
    p.addCurve(to: CGPoint(x: 0, y: 672.4), control1: CGPoint(x: 0, y: 824.3), control2: CGPoint(x: 0, y: 773.6))
    p.addLine(to: CGPoint(x: 0, y: 351.6))
    p.addCurve(to: CGPoint(x: 17.2, y: 145.2), control1: CGPoint(x: 0, y: 250.4), control2: CGPoint(x: 0, y: 199.7))
    p.addCurve(to: CGPoint(x: 145.2, y: 17.2), control1: CGPoint(x: 38.9, y: 85.7), control2: CGPoint(x: 85.7, y: 38.9))
    p.addCurve(to: CGPoint(x: 351.6, y: 0), control1: CGPoint(x: 199.7, y: 0), control2: CGPoint(x: 250.4, y: 0))
    p.closeSubpath()
    return p
}

func makeStrand1() -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: -90, y: 748))
    p.addCurve(to: CGPoint(x: 706, y: 424), control1: CGPoint(x: 300, y: 748), control2: CGPoint(x: 706, y: 690))
    return p
}

func makeArch() -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 706, y: 436))
    p.addLine(to: CGPoint(x: 706, y: 424))
    p.addArc(center: CGPoint(x: 512, y: 424), radius: 194, startAngle: 0, endAngle: .pi, clockwise: true)
    p.addLine(to: CGPoint(x: 318, y: 436))
    return p
}

func makeStrand2() -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 318, y: 424))
    p.addCurve(to: CGPoint(x: 1114, y: 748), control1: CGPoint(x: 318, y: 690), control2: CGPoint(x: 724, y: 748))
    return p
}

func strokeGrad(_ path: CGPath, width: CGFloat, _ g: CGGradient, start: CGPoint, end: CGPoint, clipRect: CGRect? = nil) {
    ctx.saveGState()
    if let clipRect { ctx.clip(to: clipRect) }
    let stroked = path.copy(strokingWithWidth: width, lineCap: .butt, lineJoin: .miter, miterLimit: 10)
    ctx.addPath(stroked)
    ctx.clip()
    ctx.drawLinearGradient(g, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

ctx.translateBy(x: 0, y: CGFloat(size))
ctx.scaleBy(x: 1, y: -1)
ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)

let tile = makeTilePath()
let ka0 = grad([rgba(45, 47, 55), rgba(15, 16, 19)], [0, 1])
let ka1 = grad([rgba(255, 90, 46), rgba(242, 64, 26), rgba(201, 35, 15)], [0, 0.45, 1])
let ka2 = grad([rgba(201, 35, 15), rgba(224, 55, 26), rgba(255, 90, 46), rgba(255, 147, 106), rgba(255, 184, 148)], [0, 0.28, 0.55, 0.80, 1])
let ka3 = grad([rgba(255, 184, 148), rgba(255, 111, 62), rgba(255, 74, 31)], [0, 0.5, 1])
let ka4 = grad([rgba(74, 8, 3, 0), rgba(74, 8, 3, 0.72)], [0, 1])
let ka5 = grad([rgba(74, 8, 3, 0), rgba(74, 8, 3, 0.72)], [0, 1])
let krw = grad([rgba(255, 255, 255, 0.34), rgba(255, 255, 255, 0.10), rgba(255, 255, 255, 0.16)], [0, 0.4, 1])

// 1. Graphite tile fill + clip
ctx.saveGState()
ctx.addPath(tile)
ctx.clip()
ctx.drawLinearGradient(ka0, start: CGPoint(x: 200, y: 0), end: CGPoint(x: 700, y: 1024), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])

// 2. Sculptural single-loop vermilion ribbon
let w: CGFloat = smallOptical ? 176 : 164
let s1 = makeStrand1()
let arch = makeArch()
let s2 = makeStrand2()

strokeGrad(s1, width: w, ka1, start: CGPoint(x: 0, y: 748), end: CGPoint(x: 624, y: 560))
if !smallOptical {
    strokeGrad(s1, width: w, ka4, start: CGPoint(x: 330, y: 650), end: CGPoint(x: 520, y: 735), clipRect: CGRect(x: -90, y: 400, width: 602, height: 500))
    strokeGrad(s1, width: w, ka5, start: CGPoint(x: 690, y: 520), end: CGPoint(x: 560, y: 650), clipRect: CGRect(x: 512, y: 400, width: 400, height: 500))
}
strokeGrad(arch, width: w, ka2, start: CGPoint(x: 640, y: 424), end: CGPoint(x: 384, y: 424))
if smallOptical {
    ctx.saveGState()
    ctx.addPath(s2)
    ctx.setStrokeColor(rgba(22, 23, 27))
    ctx.setLineWidth(246)
    ctx.strokePath()
    ctx.restoreGState()
}
strokeGrad(s2, width: w, ka3, start: CGPoint(x: 400, y: 424), end: CGPoint(x: 780, y: 800))

// 3. Specular inner glass rim clipped to squircle
strokeGrad(tile, width: smallOptical ? 40 : 12, krw, start: CGPoint(x: 512, y: 0), end: CGPoint(x: 512, y: 1024))
ctx.restoreGState()

let pngName = smallOptical ? "knot-small.png" : "knot.png"
guard let image = ctx.makeImage(),
      let destination = CGImageDestinationCreateWithURL(output.appendingPathComponent(pngName) as CFURL,
                                                        "public.png" as CFString, 1, nil) else {
    fatalError("Could not create the PNG destination")
}
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else { fatalError("Could not write the PNG") }

if !smallOptical {
    let tileD = "M351.6 0H672.4C773.6 0 824.3 0 878.8 17.2C938.3 38.9 985.1 85.7 1006.8 145.2C1024 199.7 1024 250.4 1024 351.6V672.4C1024 773.6 1024 824.3 1006.8 878.8C985.1 938.3 938.3 985.1 878.8 1006.8C824.3 1024 773.6 1024 672.4 1024H351.6C250.4 1024 199.7 1024 145.2 1006.8C85.7 985.1 38.9 938.3 17.2 878.8C0 824.3 0 773.6 0 672.4V351.6C0 250.4 0 199.7 17.2 145.2C38.9 85.7 85.7 38.9 145.2 17.2C199.7 0 250.4 0 351.6 0Z"
    let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024" role="img" aria-labelledby="title description">
      <title id="title">Knot</title>
      <desc id="description">A continuous vermilion ribbon forming a single sculptural knot across a deep graphite tile.</desc>
      <defs>
        <clipPath id="ktile"><path d="\(tileD)"/></clipPath>
        <clipPath id="kaL"><rect x="-90" y="400" width="602" height="500"/></clipPath>
        <clipPath id="kaR"><rect x="512" y="400" width="400" height="500"/></clipPath>
        <linearGradient id="ka0" gradientUnits="userSpaceOnUse" x1="200" y1="0" x2="700" y2="1024"><stop offset="0" stop-color="#2d2f37"/><stop offset="1" stop-color="#0f1013"/></linearGradient>
        <linearGradient id="ka1" gradientUnits="userSpaceOnUse" x1="0" y1="748" x2="624" y2="560"><stop offset="0" stop-color="#ff5a2e"/><stop offset="0.45" stop-color="#f2401a"/><stop offset="1" stop-color="#c9230f"/></linearGradient>
        <linearGradient id="ka2" gradientUnits="userSpaceOnUse" x1="640" y1="424" x2="384" y2="424"><stop offset="0" stop-color="#c9230f"/><stop offset="0.28" stop-color="#e0371a"/><stop offset="0.55" stop-color="#ff5a2e"/><stop offset="0.8" stop-color="#ff936a"/><stop offset="1" stop-color="#ffb894"/></linearGradient>
        <linearGradient id="ka3" gradientUnits="userSpaceOnUse" x1="400" y1="424" x2="780" y2="800"><stop offset="0" stop-color="#ffb894"/><stop offset="0.5" stop-color="#ff6f3e"/><stop offset="1" stop-color="#ff4a1f"/></linearGradient>
        <linearGradient id="ka4" gradientUnits="userSpaceOnUse" x1="330" y1="650" x2="520" y2="735"><stop offset="0" stop-color="#4a0803" stop-opacity="0"/><stop offset="1" stop-color="#4a0803" stop-opacity="0.72"/></linearGradient>
        <linearGradient id="ka5" gradientUnits="userSpaceOnUse" x1="690" y1="520" x2="560" y2="650"><stop offset="0" stop-color="#4a0803" stop-opacity="0"/><stop offset="1" stop-color="#4a0803" stop-opacity="0.72"/></linearGradient>
        <linearGradient id="krw" gradientUnits="userSpaceOnUse" x1="512" y1="0" x2="512" y2="1024"><stop offset="0" stop-color="#fff" stop-opacity="0.34"/><stop offset="0.4" stop-color="#fff" stop-opacity="0.1"/><stop offset="1" stop-color="#fff" stop-opacity="0.16"/></linearGradient>
      </defs>
      <path d="\(tileD)" fill="url(#ka0)"/>
      <g clip-path="url(#ktile)" fill="none" stroke-width="164">
        <path d="M-90 748C300 748 706 690 706 424" stroke="url(#ka1)"/>
        <g clip-path="url(#kaL)"><path d="M-90 748C300 748 706 690 706 424" stroke="url(#ka4)"/></g>
        <g clip-path="url(#kaR)"><path d="M-90 748C300 748 706 690 706 424" stroke="url(#ka5)"/></g>
        <path d="M706 436V424A194 194 0 0 0 318 424V436" stroke="url(#ka2)"/>
        <path d="M318 424C318 690 724 748 1114 748" stroke="url(#ka3)"/>
      </g>
      <path d="\(tileD)" fill="none" stroke="url(#krw)" stroke-width="12" clip-path="url(#ktile)"/>
    </svg>
    """
    try svg.write(to: output.appendingPathComponent("knot.svg"), atomically: true, encoding: .utf8)
}
