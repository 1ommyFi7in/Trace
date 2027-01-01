// Draw the Orbit icon in a 100-unit coordinate system at each icon resolution.
import AppKit

private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

private func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(
        colorSpace: colorSpace,
        components: [
            CGFloat((hex >> 16) & 255) / 255,
            CGFloat((hex >> 8) & 255) / 255,
            CGFloat(hex & 255) / 255,
            alpha
        ]
    )!
}

private func shape(_ draw: (CGMutablePath) -> Void) -> CGPath {
    let path = CGMutablePath()
    draw(path)
    path.closeSubpath()
    return path
}

private extension CGMutablePath {
    func start(_ x: CGFloat, _ y: CGFloat) {
        move(to: CGPoint(x: x, y: y))
    }

    func curve(_ x1: CGFloat, _ y1: CGFloat, _ x2: CGFloat, _ y2: CGFloat, _ x: CGFloat, _ y: CGFloat) {
        addCurve(to: CGPoint(x: x, y: y), control1: CGPoint(x: x1, y: y1), control2: CGPoint(x: x2, y: y2))
    }
}

private extension CGContext {
    func fill(_ path: CGPath, _ color: CGColor) {
        setFillColor(color)
        addPath(path)
        fillPath()
    }

    func shade(_ path: CGPath, from start: CGPoint, to end: CGPoint, colors: [CGColor]) {
        saveGState()
        addPath(path)
        clip()
        let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: nil)!
        drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        restoreGState()
    }

    func glow(at center: CGPoint, radius: CGFloat, tint: UInt32, opacity: CGFloat) {
        let colors = [color(tint, alpha: opacity), color(tint, alpha: opacity * 0.25), color(tint, alpha: 0)]
        let gradient = CGGradient(colorsSpace: colorSpace, colors: colors as CFArray, locations: [0, 0.52, 1])!
        drawRadialGradient(gradient, startCenter: center, startRadius: 0, endCenter: center, endRadius: radius, options: [])
    }
}

private func icon(pixels: Int) -> CGImage {
    let context = CGContext(
        data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let scale = CGFloat(pixels) / 100
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)

    let tile = shape {
        $0.start(50, 8)
        $0.curve(89, 8, 92, 11, 92, 50)
        $0.curve(92, 89, 89, 92, 50, 92)
        $0.curve(11, 92, 8, 89, 8, 50)
        $0.curve(8, 11, 11, 8, 50, 8)
    }

    context.saveGState()
    // Core Graphics shadow dimensions are device-space pixels.
    context.setShadow(offset: CGSize(width: 0, height: -1.65 * scale), blur: 2.7 * scale, color: color(0x08092B, alpha: 0.39))
    context.fill(tile, color(0xFFFFFF))
    context.restoreGState()

    context.saveGState()
    context.addPath(tile)
    context.clip()

    // Tilt the orbit, then turn the same folded ribbon through three equal arcs.
    context.saveGState()
    context.translateBy(x: 50, y: 50)
    if pixels <= 32 {
        context.scaleBy(x: 1.08, y: 1.08)
    }
    context.rotate(by: -.pi / 5)
    context.scaleBy(x: 1.064, y: 0.937)
    context.rotate(by: 2 * .pi / 5)

    func leadingEdge(_ path: CGMutablePath) {
        path.curve(0.2, -33, 12, -32, 22, -21)
        path.curve(7, -28, -8, -22, -12, -9)
        path.curve(-15.27, 0, -6.79, 10.44, -1.79, 14.89)
    }

    let ribbon = shape {
        $0.start(-25, 4)
        $0.curve(-30, -10, -27, -25, -10, -30)
        leadingEdge($0)
        $0.curve(-11.79, 9.89, -20, 18, -25, 4)
    }
    let face = shape {
        $0.start(-10, -30)
        leadingEdge($0)
        $0.curve(-20, 6, -30, -19, -10, -30)
    }
    let palettes: [(shade: UInt32, base: UInt32, mid: UInt32, light: UInt32, tip: UInt32)] = [
        (0x01097D, 0x0246F1, 0x0087FF, 0x00D6FF, 0x0078FF),
        (0x0B036C, 0x290DCA, 0x5431FF, 0x885BFF, 0x451AFF),
        (0x530080, 0xA3079B, 0xFF215F, 0xFF8449, 0xFF441A)
    ]

    // Paint the undersides together so each tip crosses the following ribbon.
    context.setShadow(offset: CGSize(width: 0, height: -scale), blur: 1.8 * scale, color: color(0x180548, alpha: 0.14))
    context.beginTransparencyLayer(auxiliaryInfo: nil)
    for palette in palettes {
        context.shade(ribbon, from: CGPoint(x: -13, y: -30), to: CGPoint(x: -17, y: 12),
                      colors: [color(palette.tip), color(palette.mid), color(palette.base), color(palette.shade)])
        context.rotate(by: 2 * .pi / 3)
    }
    for palette in palettes {
        context.shade(face, from: CGPoint(x: -18, y: 13), to: CGPoint(x: 9, y: -32),
                      colors: [color(palette.base), color(palette.mid), color(palette.light), color(palette.tip)])
        context.saveGState()
        context.addPath(face)
        context.clip()
        context.glow(at: CGPoint(x: -6, y: -19), radius: 21, tint: 0xFFFFFF, opacity: 0.29)
        context.setStrokeColor(color(0xFFFFFF, alpha: 0.42))
        context.setLineWidth(0.45)
        context.addPath(face)
        context.strokePath()
        context.restoreGState()
        context.rotate(by: 2 * .pi / 3)
    }
    context.endTransparencyLayer()
    context.restoreGState()

    if pixels >= 64 {
        context.setLineWidth(0.6)
        context.setStrokeColor(color(0x111838, alpha: 0.10))
        context.addPath(tile)
        context.strokePath()
    }
    context.restoreGState()
    return context.makeImage()!
}

let iconset = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let representations = [
    ("16x16", 16), ("16x16@2x", 32), ("32x32", 32), ("32x32@2x", 64),
    ("128x128", 128), ("128x128@2x", 256), ("256x256", 256), ("256x256@2x", 512),
    ("512x512", 512), ("512x512@2x", 1024)
]
var rendered: [Int: Data] = [:]
for (name, pixels) in representations {
    if rendered[pixels] == nil {
        let bitmap = NSBitmapImageRep(cgImage: icon(pixels: pixels))
        rendered[pixels] = bitmap.representation(using: .png, properties: [:])!
    }
    try rendered[pixels]!.write(to: iconset.appendingPathComponent("icon_\(name).png"))
}
