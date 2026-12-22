// Draw the Trace landscape in a 100-unit coordinate system at each icon resolution.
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

    func line(_ x: CGFloat, _ y: CGFloat) {
        addLine(to: CGPoint(x: x, y: y))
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
    context.setShadow(offset: CGSize(width: 0, height: -1.65 * scale), blur: 2.7 * scale, color: color(0x0D082B, alpha: 0.51))
    context.fill(tile, color(0x21174A))
    context.restoreGState()

    context.saveGState()
    context.addPath(tile)
    context.clip()
    context.shade(tile, from: CGPoint(x: 22, y: 14), to: CGPoint(x: 70, y: 81),
                  colors: [color(0x201743), color(0x453066), color(0x8B5C8F)])
    let sunCenter = CGPoint(x: 68, y: 31)
    context.glow(at: sunCenter, radius: 47, tint: 0xEF9D91, opacity: 0.72)

    let sun = CGPath(ellipseIn: CGRect(x: 59.5, y: 22.5, width: 17, height: 17), transform: nil)
    context.glow(at: sunCenter, radius: 17, tint: 0xFFC18B, opacity: 0.55)
    context.shade(sun, from: CGPoint(x: 68, y: 22.5), to: CGPoint(x: 68, y: 39.5),
                  colors: [color(0xFFF1CF), color(0xFFD09B), color(0xF2A49A)])

    let distantRidge = shape {
        $0.start(6, 55)
        $0.curve(18, 48, 24, 37, 31, 37)
        $0.curve(38, 37, 46, 50, 54, 51)
        $0.curve(64, 52, 72, 43, 81, 42)
        $0.curve(86, 41, 90, 43, 94, 45)
        $0.line(94, 94)
        $0.line(6, 94)
    }
    context.shade(distantRidge, from: CGPoint(x: 35, y: 35), to: CGPoint(x: 46, y: 81),
                  colors: [color(0x9469A5), color(0x503572), color(0x3A245F)])

    let ridge = shape {
        $0.start(6, 64)
        $0.curve(17, 61, 23, 43, 33, 44)
        $0.curve(40, 44, 48, 60, 57, 61)
        $0.curve(70, 62, 79, 46, 89, 48)
        $0.line(94, 50)
        $0.line(94, 94)
        $0.line(6, 94)
    }
    context.shade(ridge, from: CGPoint(x: 70, y: 45), to: CGPoint(x: 38, y: 87),
                  colors: [color(0x67428D), color(0x3F286B), color(0x211746)])

    let foreground = shape {
        $0.start(6, 76)
        $0.curve(22, 68, 34, 77, 52, 69)
        $0.curve(72, 60, 77, 63, 94, 59)
        $0.line(94, 94)
        $0.line(6, 94)
    }
    context.shade(foreground, from: CGPoint(x: 64, y: 59), to: CGPoint(x: 49, y: 94),
                  colors: [color(0x46306F), color(0x271A51), color(0x1D1539)])

    // A broad ribbon in the foreground narrows where it reaches the skyline.
    let trail = shape {
        $0.start(22, 55)
        $0.curve(26, 52, 31, 55, 35, 60)
        $0.line(42, 69)
        $0.curve(43, 70.5, 45, 71, 46.5, 69)
        $0.curve(59, 52, 70, 48, 79, 47)
        $0.curve(81, 47, 82, 48.5, 80, 50)
        $0.curve(69, 56, 61, 64, 52, 77)
        $0.curve(48, 83, 40, 84, 35, 79)
        $0.line(22, 65)
        $0.curve(18, 61, 19, 57, 22, 55)
    }

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -2 * scale), blur: 2.5 * scale, color: color(0x0F0A29, alpha: 0.57))
    context.fill(trail, color(0xCF958F))
    context.restoreGState()
    context.shade(trail, from: CGPoint(x: 56, y: 50), to: CGPoint(x: 42, y: 83),
                  colors: [color(0xFFF7DD), color(0xFFE5CC), color(0xE5AEB7)])

    if pixels >= 64 {
        let highlight = shape {
            $0.start(22, 56)
            $0.curve(27, 54, 32, 57, 35, 61)
            $0.line(42, 70)
            $0.curve(44, 72, 46, 71, 47, 69)
            $0.curve(61, 52, 71, 48, 80, 48)
            $0.curve(68, 52, 59, 59, 48, 73)
            $0.curve(46, 76, 42, 75, 40, 73)
            $0.line(32, 63)
            $0.curve(29, 59, 25, 57, 22, 56)
        }
        context.fill(highlight, color(0xFFFFF4, alpha: 0.37))
        context.setLineWidth(0.6)
        context.setStrokeColor(color(0xFBE8FF, alpha: 0.29))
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
