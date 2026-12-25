import CoreGraphics
import ImageIO
import Foundation

let outputPath = CommandLine.arguments.dropFirst().first ?? "AppIcon.png"
let size = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()
let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

 guard let context = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: size * 4,
    space: colorSpace,
    bitmapInfo: bitmapInfo
) else {
    fatalError("Could not create icon drawing context")
}

let canvas = CGRect(x: 0, y: 0, width: size, height: size)
context.clear(canvas)
context.setAllowsAntialiasing(true)
context.setShouldAntialias(true)

let iconRect = canvas.insetBy(dx: 72, dy: 72)
let iconPath = CGPath(roundedRect: iconRect, cornerWidth: 205, cornerHeight: 205, transform: nil)

context.saveGState()
context.addPath(iconPath)
context.clip()

let gradientColors = [
    CGColor(red: 0.17, green: 0.12, blue: 0.52, alpha: 1),
    CGColor(red: 0.27, green: 0.20, blue: 0.82, alpha: 1),
    CGColor(red: 0.07, green: 0.62, blue: 0.82, alpha: 1)
] as CFArray
let locations: [CGFloat] = [0, 0.52, 1]
let gradient = CGGradient(colorsSpace: colorSpace, colors: gradientColors, locations: locations)!
context.drawLinearGradient(
    gradient,
    start: CGPoint(x: 130, y: 920),
    end: CGPoint(x: 900, y: 120),
    options: []
)

// A soft highlight gives the icon depth while keeping it legible in the Dock.
let highlight = CGGradient(
    colorsSpace: colorSpace,
    colors: [
        CGColor(red: 1, green: 1, blue: 1, alpha: 0.20),
        CGColor(red: 1, green: 1, blue: 1, alpha: 0)
    ] as CFArray,
    locations: [0, 1]
)!
context.drawRadialGradient(
    highlight,
    startCenter: CGPoint(x: 280, y: 790),
    startRadius: 0,
    endCenter: CGPoint(x: 280, y: 790),
    endRadius: 620,
    options: []
)
context.restoreGState()

// Film strip body.
let filmRect = CGRect(x: 174, y: 245, width: 360, height: 535)
let filmPath = CGPath(roundedRect: filmRect, cornerWidth: 54, cornerHeight: 54, transform: nil)
context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -14), blur: 24, color: CGColor(gray: 0, alpha: 0.28))
context.addPath(filmPath)
context.setFillColor(CGColor(red: 0.04, green: 0.05, blue: 0.14, alpha: 0.94))
context.fillPath()
context.restoreGState()

// Film perforations.
context.setFillColor(CGColor(red: 0.73, green: 0.78, blue: 0.98, alpha: 0.86))
for y in stride(from: 292, through: 716, by: 88) {
    for x in [202, 450] {
        let hole = CGRect(x: x, y: y, width: 54, height: 34)
        context.addPath(CGPath(roundedRect: hole, cornerWidth: 10, cornerHeight: 10, transform: nil))
        context.fillPath()
    }
}

// Individual film frames.
context.setFillColor(CGColor(red: 0.24, green: 0.29, blue: 0.56, alpha: 0.82))
for y in [320, 410, 500, 590, 680] {
    let frame = CGRect(x: 278, y: y, width: 132, height: 58)
    context.addPath(CGPath(roundedRect: frame, cornerWidth: 12, cornerHeight: 12, transform: nil))
    context.fillPath()
}

// Conversion arrow.
context.saveGState()
context.setShadow(offset: CGSize(width: 0, height: -10), blur: 18, color: CGColor(gray: 0, alpha: 0.25))
context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
context.setLineWidth(72)
context.setLineCap(.round)
context.setLineJoin(.round)

let shaft = CGMutablePath()
shaft.move(to: CGPoint(x: 448, y: 510))
shaft.addLine(to: CGPoint(x: 748, y: 510))
context.addPath(shaft)
context.strokePath()

let arrow = CGMutablePath()
arrow.move(to: CGPoint(x: 670, y: 640))
arrow.addLine(to: CGPoint(x: 812, y: 510))
arrow.addLine(to: CGPoint(x: 670, y: 380))
arrow.closeSubpath()
context.addPath(arrow)
context.fillPath()
context.restoreGState()

// Outline to keep the rounded silhouette crisp against light Dock backgrounds.
context.addPath(iconPath)
context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
context.setLineWidth(6)
context.strokePath()

guard let image = context.makeImage(),
      let destination = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: outputPath) as CFURL,
        "public.png" as CFString,
        1,
        nil
      ) else {
    fatalError("Could not create PNG icon")
}
CGImageDestinationAddImage(destination, image, nil)
guard CGImageDestinationFinalize(destination) else {
    fatalError("Could not write PNG icon")
}
