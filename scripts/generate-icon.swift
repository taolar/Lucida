import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// 生成 Lucida · 明室 原生暗房棱镜图标 (AppIcon.iconset)
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <out.iconset>\n", stderr)
    exit(2)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try? FileManager.default.removeItem(at: outDir)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

func renderIcon(size: Int) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.displayP3)!
    let ctx = CGContext(
        data: nil, width: size, height: size,
        bitsPerComponent: 8, bytesPerRow: size * 4, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    let s = CGFloat(size)
    let pad = s * 0.08
    let rect = CGRect(x: pad, y: pad, width: s - 2 * pad, height: s - 2 * pad)
    let radius = s * 0.22

    // 圆角黑曜石暗房底板
    let bgPath = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let bgColors = [
        CGColor(colorSpace: cs, components: [0.11, 0.13, 0.19, 1.0])!,
        CGColor(colorSpace: cs, components: [0.05, 0.06, 0.09, 1.0])!,
    ] as CFArray
    let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])

    // 柔和蓝青色顶部微光
    let glowColors = [
        CGColor(colorSpace: cs, components: [0.35, 0.62, 1.0, 0.28])!,
        CGColor(colorSpace: cs, components: [0.35, 0.62, 1.0, 0.0])!,
    ] as CFArray
    let glowGrad = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0.0, 1.0])!
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: CGPoint(x: s * 0.5, y: s * 0.68), startRadius: 0,
        endCenter: CGPoint(x: s * 0.5, y: s * 0.58), endRadius: s * 0.45,
        options: []
    )

    // 左侧入射光束
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.95, 0.97, 1.0, 0.85])!)
    ctx.setLineWidth(s * 0.022)
    ctx.setLineCap(.round)
    ctx.move(to: CGPoint(x: s * 0.16, y: s * 0.44))
    ctx.addLine(to: CGPoint(x: s * 0.42, y: s * 0.52))
    ctx.strokePath()

    // 右侧折射彩虹光带（极克制的 Display P3 棱镜色散）
    let rays: [(CGFloat, [CGFloat])] = [
        (0.032, [0.98, 0.42, 0.42, 0.82]),
        (0.010, [0.98, 0.82, 0.36, 0.80]),
        (-0.012, [0.36, 0.88, 0.66, 0.80]),
        (-0.034, [0.38, 0.70, 1.00, 0.85]),
    ]
    for (dy, rgba) in rays {
        ctx.setStrokeColor(CGColor(colorSpace: cs, components: rgba)!)
        ctx.setLineWidth(s * 0.018)
        ctx.move(to: CGPoint(x: s * 0.58, y: s * (0.50 + dy * 0.4)))
        ctx.addLine(to: CGPoint(x: s * 0.84, y: s * (0.43 + dy * 2.1)))
        ctx.strokePath()
    }

    // 中央明室玻璃棱镜三角形
    let prism = CGMutablePath()
    prism.move(to: CGPoint(x: s * 0.50, y: s * 0.74))
    prism.addLine(to: CGPoint(x: s * 0.29, y: s * 0.31))
    prism.addLine(to: CGPoint(x: s * 0.71, y: s * 0.31))
    prism.closeSubpath()

    ctx.saveGState()
    ctx.addPath(prism)
    ctx.clip()
    let prismColors = [
        CGColor(colorSpace: cs, components: [0.95, 0.98, 1.0, 0.32])!,
        CGColor(colorSpace: cs, components: [0.55, 0.76, 1.0, 0.14])!,
    ] as CFArray
    let prismGrad = CGGradient(colorsSpace: cs, colors: prismColors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(prismGrad, start: CGPoint(x: s * 0.5, y: s * 0.75), end: CGPoint(x: s * 0.5, y: s * 0.30), options: [])
    ctx.restoreGState()

    ctx.addPath(prism)
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [0.92, 0.96, 1.0, 0.88])!)
    ctx.setLineWidth(s * 0.020)
    ctx.setLineJoin(.round)
    ctx.strokePath()

    // 外框高光细描边
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(colorSpace: cs, components: [1.0, 1.0, 1.0, 0.18])!)
    ctx.setLineWidth(s * 0.012)
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

for (name, px) in specs {
    let img = renderIcon(size: px)
    let dst = outDir.appendingPathComponent(name)
    let dest = CGImageDestinationCreateWithURL(dst as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    CGImageDestinationFinalize(dest)
}
print("ICONSET_OK: \(outDir.path)")
