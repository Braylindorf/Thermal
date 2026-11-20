#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Generates Support/AppIcon.icns for Mac Fan Control using CoreGraphics only.
// Works from any current working directory and with spaces in paths.
//
// Usage:
//   swift scripts/make-icon.swift [--output <path/to/AppIcon.icns>] [--keep-pngs <dir>]

struct Options {
    var outputPath: String
    var keepPNGsDir: String?
}

func parseOptions() -> Options {
    let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
    let projectRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
    var outputPath = projectRoot.appendingPathComponent("Support/AppIcon.icns").path
    var keepPNGsDir: String? = nil

    var i = 1
    let args = CommandLine.arguments
    while i < args.count {
        switch args[i] {
        case "--output":
            guard i + 1 < args.count else {
                fputs("error: --output requires a path\n", stderr)
                exit(2)
            }
            outputPath = args[i + 1]
            i += 2
        case "--keep-pngs":
            guard i + 1 < args.count else {
                fputs("error: --keep-pngs requires a directory path\n", stderr)
                exit(2)
            }
            keepPNGsDir = args[i + 1]
            i += 2
        default:
            fputs("error: unknown argument: \(args[i])\n", stderr)
            exit(2)
        }
    }
    return Options(outputPath: outputPath, keepPNGsDir: keepPNGsDir)
}

func rgba(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0, in space: CGColorSpace) -> CGColor {
    CGColor(colorSpace: space, components: [r, g, b, a])!
}

/// Draws a continuous-style macOS rounded rect path in a 1024x1024 coordinate space.
func roundedPlatePath(rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

/// Renders the Mac Fan Control app icon at `pixelSize x pixelSize` pixels.
func renderIcon(pixelSize: Int) -> CGImage {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: space,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        fatalError("Failed to create CGContext for size \(pixelSize)")
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Normalize drawing into a 1024x1024 coordinate system (origin bottom-left).
    let scale = CGFloat(pixelSize) / 1024.0
    ctx.scaleBy(x: scale, y: scale)

    let plateRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let plateRadius: CGFloat = 185
    let platePath = roundedPlatePath(rect: plateRect, radius: plateRadius)

    // 1. Soft exterior drop shadow (standard macOS icon elevation).
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 32,
        color: rgba(0.0, 0.0, 0.0, 0.42, in: space)
    )
    ctx.addPath(platePath)
    ctx.setFillColor(rgba(0.11, 0.14, 0.19, 1.0, in: space))
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Main metallic space-slate rounded-rect plate.
    ctx.saveGState()
    ctx.addPath(platePath)
    ctx.clip()

    let bgColors = [
        rgba(0.25, 0.30, 0.38, 1.0, in: space), // top cool slate highlight
        rgba(0.15, 0.19, 0.25, 1.0, in: space), // mid graphite
        rgba(0.09, 0.11, 0.16, 1.0, in: space), // deep bottom slate
    ] as CFArray
    let bgGradient = CGGradient(colorsSpace: space, colors: bgColors, locations: [0.0, 0.52, 1.0])!
    ctx.drawLinearGradient(
        bgGradient,
        start: CGPoint(x: 512, y: plateRect.maxY),
        end: CGPoint(x: 512, y: plateRect.minY),
        options: []
    )

    // Subtle cool-blue atmospheric glow behind the impeller.
    let ambientGlowColors = [
        rgba(0.28, 0.68, 0.98, 0.18, in: space),
        rgba(0.20, 0.50, 0.85, 0.05, in: space),
        rgba(0.0, 0.0, 0.0, 0.0, in: space),
    ] as CFArray
    let ambientGlow = CGGradient(colorsSpace: space, colors: ambientGlowColors, locations: [0.0, 0.55, 1.0])!
    ctx.drawRadialGradient(
        ambientGlow,
        startCenter: CGPoint(x: 512, y: 540),
        startRadius: 20,
        endCenter: CGPoint(x: 512, y: 512),
        endRadius: 430,
        options: []
    )

    // Subtle specular sheen along top edge of plate.
    let sheenRect = CGRect(x: 100, y: 740, width: 824, height: 184)
    let sheenColors = [
        rgba(1.0, 1.0, 1.0, 0.11, in: space),
        rgba(1.0, 1.0, 1.0, 0.0, in: space),
    ] as CFArray
    let sheenGrad = CGGradient(colorsSpace: space, colors: sheenColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        sheenGrad,
        start: CGPoint(x: 512, y: sheenRect.maxY),
        end: CGPoint(x: 512, y: sheenRect.minY),
        options: []
    )
    ctx.restoreGState()

    // Crisp inner rim highlight on plate.
    ctx.saveGState()
    let innerRimRect = plateRect.insetBy(dx: 3, dy: 3)
    ctx.addPath(roundedPlatePath(rect: innerRimRect, radius: plateRadius - 3))
    ctx.setLineWidth(4.5)
    ctx.setStrokeColor(rgba(1.0, 1.0, 1.0, 0.15, in: space))
    ctx.strokePath()
    ctx.restoreGState()

    let center = CGPoint(x: 512, y: 512)

    // 3. Outer machined circular bezel ring around the fan shroud.
    let bezelOuterRadius: CGFloat = 322
    let cavityRadius: CGFloat = 294

    ctx.saveGState()
    let bezelPath = CGMutablePath()
    bezelPath.addArc(center: center, radius: bezelOuterRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.addPath(bezelPath)
    ctx.clip()

    let bezelColors = [
        rgba(0.46, 0.53, 0.63, 0.85, in: space),
        rgba(0.20, 0.25, 0.33, 0.90, in: space),
        rgba(0.36, 0.43, 0.54, 0.75, in: space),
    ] as CFArray
    let bezelGrad = CGGradient(colorsSpace: space, colors: bezelColors, locations: [0.0, 0.5, 1.0])!
    ctx.drawLinearGradient(
        bezelGrad,
        start: CGPoint(x: 512, y: center.y + bezelOuterRadius),
        end: CGPoint(x: 512, y: center.y - bezelOuterRadius),
        options: []
    )
    ctx.restoreGState()

    // 4. Deep recessed circular fan cavity.
    ctx.saveGState()
    let cavityPath = CGMutablePath()
    cavityPath.addArc(center: center, radius: cavityRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.addPath(cavityPath)
    ctx.clip()

    let cavityColors = [
        rgba(0.11, 0.14, 0.20, 1.0, in: space),
        rgba(0.06, 0.08, 0.12, 1.0, in: space),
    ] as CFArray
    let cavityGrad = CGGradient(colorsSpace: space, colors: cavityColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        cavityGrad,
        startCenter: CGPoint(x: 512, y: 500),
        startRadius: 30,
        endCenter: center,
        endRadius: cavityRadius,
        options: []
    )

    // Subtle concentric machined airflow ring inside cavity.
    ctx.setStrokeColor(rgba(0.45, 0.78, 1.0, 0.14, in: space))
    ctx.setLineWidth(4.0)
    ctx.addArc(center: center, radius: cavityRadius - 10, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()

    // 5. Sculpted 7-blade swept turbine impeller.
    let bladeCount = 7
    let innerR: CGFloat = 78
    let outerR: CGFloat = 266

    // Build a single aerodynamic swept blade path anchored at the origin.
    func makeBladePath() -> CGPath {
        let p = CGMutablePath()
        let rootAngle1: CGFloat = -0.22
        let rootAngle2: CGFloat = 0.28
        let tipAngle1: CGFloat = 0.24
        let tipAngle2: CGFloat = 0.84

        let r1 = CGPoint(x: cos(rootAngle1) * innerR, y: sin(rootAngle1) * innerR)
        let t1 = CGPoint(x: cos(tipAngle1) * (outerR - 4), y: sin(tipAngle1) * (outerR - 4))
        let t2 = CGPoint(x: cos(tipAngle2) * (outerR - 6), y: sin(tipAngle2) * (outerR - 6))
        let r2 = CGPoint(x: cos(rootAngle2) * innerR, y: sin(rootAngle2) * innerR)

        p.move(to: r1)
        // Leading edge (sweeps smoothly forward)
        p.addCurve(
            to: t1,
            control1: CGPoint(x: cos(-0.08) * 145, y: sin(-0.08) * 145),
            control2: CGPoint(x: cos(0.06) * 230, y: sin(0.06) * 230)
        )
        // Smooth curved outer tip arc along impeller rim
        p.addCurve(
            to: t2,
            control1: CGPoint(x: cos(0.42) * (outerR + 8), y: sin(0.42) * (outerR + 8)),
            control2: CGPoint(x: cos(0.66) * (outerR + 6), y: sin(0.66) * (outerR + 6))
        )
        // Trailing edge (sweeps smoothly back to hub)
        p.addCurve(
            to: r2,
            control1: CGPoint(x: cos(0.68) * 215, y: sin(0.68) * 215),
            control2: CGPoint(x: cos(0.45) * 145, y: sin(0.45) * 145)
        )
        p.closeSubpath()
        return p
    }

    let singleBlade = makeBladePath()

    // Soft blade drop shadow into the recessed cavity.
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.setShadow(
        offset: CGSize(width: 0, height: -10),
        blur: 18,
        color: rgba(0.0, 0.0, 0.0, 0.65, in: space)
    )
    for i in 0..<bladeCount {
        ctx.saveGState()
        let angle = CGFloat(i) * (2.0 * .pi / CGFloat(bladeCount)) + 0.18
        ctx.rotate(by: angle)
        ctx.addPath(singleBlade)
        ctx.setFillColor(rgba(0.75, 0.82, 0.90, 1.0, in: space))
        ctx.fillPath()
        ctx.restoreGState()
    }
    ctx.restoreGState()

    // Shaded metallic blades with cool-silver-to-ice-blue gradient.
    let bladeColors = [
        rgba(0.95, 0.97, 1.00, 1.0, in: space), // bright machined aluminum tip
        rgba(0.76, 0.84, 0.93, 1.0, in: space), // mid brushed silver
        rgba(0.49, 0.59, 0.72, 1.0, in: space), // shaded root
    ] as CFArray
    let bladeGrad = CGGradient(colorsSpace: space, colors: bladeColors, locations: [0.0, 0.55, 1.0])!

    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    for i in 0..<bladeCount {
        ctx.saveGState()
        let angle = CGFloat(i) * (2.0 * .pi / CGFloat(bladeCount)) + 0.18
        ctx.rotate(by: angle)

        ctx.saveGState()
        ctx.addPath(singleBlade)
        ctx.clip()
        ctx.drawLinearGradient(
            bladeGrad,
            start: CGPoint(x: 110, y: 240),
            end: CGPoint(x: 90, y: -15),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
        ctx.restoreGState()

        // Crisp subtle leading-edge specular stroke.
        ctx.addPath(singleBlade)
        ctx.setLineWidth(2.5)
        ctx.setStrokeColor(rgba(1.0, 1.0, 1.0, 0.35, in: space))
        ctx.strokePath()

        ctx.restoreGState()
    }
    ctx.restoreGState()

    // 6. Machined center hub.
    let hubOuterRadius: CGFloat = 94
    let hubInnerRadius: CGFloat = 68

    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -6),
        blur: 14,
        color: rgba(0.0, 0.0, 0.0, 0.55, in: space)
    )
    ctx.addArc(center: center, radius: hubOuterRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setFillColor(rgba(0.24, 0.29, 0.37, 1.0, in: space))
    ctx.fillPath()
    ctx.restoreGState()

    // Outer silver hub collar.
    ctx.saveGState()
    let hubOuterPath = CGMutablePath()
    hubOuterPath.addArc(center: center, radius: hubOuterRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.addPath(hubOuterPath)
    ctx.clip()
    let collarColors = [
        rgba(0.92, 0.95, 0.99, 1.0, in: space),
        rgba(0.62, 0.70, 0.80, 1.0, in: space),
        rgba(0.38, 0.45, 0.55, 1.0, in: space),
    ] as CFArray
    let collarGrad = CGGradient(colorsSpace: space, colors: collarColors, locations: [0.0, 0.55, 1.0])!
    ctx.drawLinearGradient(
        collarGrad,
        start: CGPoint(x: 512, y: center.y + hubOuterRadius),
        end: CGPoint(x: 512, y: center.y - hubOuterRadius),
        options: []
    )
    ctx.restoreGState()

    // Dark anodized hub cap.
    ctx.saveGState()
    let hubInnerPath = CGMutablePath()
    hubInnerPath.addArc(center: center, radius: hubInnerRadius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.addPath(hubInnerPath)
    ctx.clip()
    let capColors = [
        rgba(0.26, 0.32, 0.42, 1.0, in: space),
        rgba(0.11, 0.14, 0.20, 1.0, in: space),
    ] as CFArray
    let capGrad = CGGradient(colorsSpace: space, colors: capColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(
        capGrad,
        start: CGPoint(x: 512, y: center.y + hubInnerRadius),
        end: CGPoint(x: 512, y: center.y - hubInnerRadius),
        options: []
    )
    ctx.restoreGState()

    // Cool sky-blue precision center accent ring & core dot (evokes active cooling).
    ctx.saveGState()
    ctx.addArc(center: center, radius: 34, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.setLineWidth(7.5)
    ctx.setStrokeColor(rgba(0.32, 0.76, 1.0, 0.90, in: space))
    ctx.strokePath()

    let dotPath = CGMutablePath()
    dotPath.addArc(center: center, radius: 14, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    ctx.addPath(dotPath)
    ctx.clip()
    let dotColors = [
        rgba(0.62, 0.90, 1.0, 1.0, in: space),
        rgba(0.18, 0.58, 0.98, 1.0, in: space),
    ] as CFArray
    let dotGrad = CGGradient(colorsSpace: space, colors: dotColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        dotGrad,
        startCenter: CGPoint(x: 508, y: 517),
        startRadius: 0,
        endCenter: center,
        endRadius: 15,
        options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    )
    ctx.restoreGState()

    guard let image = ctx.makeImage() else {
        fatalError("Failed to create CGImage for size \(pixelSize)")
    }
    return image
}

func writePNG(_ image: CGImage, to url: URL) throws {
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "make-icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot create PNG destination at \(url.path)"])
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw NSError(domain: "make-icon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to write PNG at \(url.path)"])
    }
}

let options = parseOptions()
let fileManager = FileManager.default
let outputURL = URL(fileURLWithPath: options.outputPath).standardizedFileURL

// Required iconutil entries for a complete macOS .icns file.
let iconSpecs: [(filename: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

let tempBase = fileManager.temporaryDirectory.appendingPathComponent("MacFanControl-icon-\(UUID().uuidString)")
let iconsetURL = tempBase.appendingPathComponent("AppIcon.iconset")

do {
    try fileManager.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
    defer {
        try? fileManager.removeItem(at: tempBase)
    }

    var renderedCache: [Int: CGImage] = [:]
    for spec in iconSpecs {
        let image = renderedCache[spec.pixels] ?? {
            let img = renderIcon(pixelSize: spec.pixels)
            renderedCache[spec.pixels] = img
            return img
        }()
        try writePNG(image, to: iconsetURL.appendingPathComponent(spec.filename))
    }

    if let keepDir = options.keepPNGsDir {
        let keepURL = URL(fileURLWithPath: keepDir).standardizedFileURL
        try fileManager.createDirectory(at: keepURL, withIntermediateDirectories: true)
        for spec in iconSpecs {
            let src = iconsetURL.appendingPathComponent(spec.filename)
            let dst = keepURL.appendingPathComponent(spec.filename)
            if fileManager.fileExists(atPath: dst.path) {
                try fileManager.removeItem(at: dst)
            }
            try fileManager.copyItem(at: src, to: dst)
        }
    }

    try fileManager.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
    process.arguments = ["-c", "icns", iconsetURL.path, "-o", outputURL.path]
    let errPipe = Pipe()
    process.standardError = errPipe
    try process.run()
    process.waitUntilExit()

    guard process.terminationStatus == 0 else {
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        fputs("error: iconutil failed (\(process.terminationStatus)): \(errText)\n", stderr)
        exit(1)
    }

    print("Generated \(outputURL.path)")
} catch {
    fputs("error: \(error.localizedDescription)\n", stderr)
    exit(1)
}
