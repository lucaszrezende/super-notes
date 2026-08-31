#!/usr/bin/env swift
// Gera o ícone do app programaticamente (sem assets externos, sem Xcode).
// Uso: swift scripts/make_icon.swift <pasta-de-saida>
import AppKit
import Foundation

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "./.build/icon"
let iconset = URL(fileURLWithPath: outDir).appendingPathComponent("AppIcon.iconset")
try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func draw(size: Int) -> NSBitmapImageRep? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ) else { return nil }
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    guard let ctx = NSGraphicsContext.current?.cgContext else { return nil }

    // Squircle de fundo com gradiente diagonal (índigo -> violeta).
    let inset = s * 0.06
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = CGPath(roundedRect: rect, cornerWidth: s * 0.225, cornerHeight: s * 0.225, transform: nil)
    ctx.saveGState()
    ctx.addPath(path); ctx.clip()
    let colors = [
        NSColor(calibratedRed: 0.36, green: 0.31, blue: 0.94, alpha: 1).cgColor,
        NSColor(calibratedRed: 0.62, green: 0.27, blue: 0.92, alpha: 1).cgColor
    ] as CFArray
    if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
        ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX, y: rect.maxY),
                               end: CGPoint(x: rect.maxX, y: rect.minY), options: [])
    }
    ctx.restoreGState()

    // Onda sonora: barras verticais arredondadas de alturas variadas.
    let bars: [CGFloat] = [0.22, 0.42, 0.68, 1.0, 0.74, 0.46, 0.26]
    let barW = s * 0.052
    let gap = s * 0.038
    let totalW = CGFloat(bars.count) * barW + CGFloat(bars.count - 1) * gap
    var x = (s - totalW) / 2
    let maxH = s * 0.42
    ctx.setFillColor(NSColor.white.withAlphaComponent(0.96).cgColor)
    for b in bars {
        let h = maxH * b
        let barRect = CGRect(x: x, y: (s - h) / 2, width: barW, height: h)
        ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: barW / 2, cornerHeight: barW / 2, transform: nil))
        ctx.fillPath()
        x += barW + gap
    }

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let sizes: [(Int, String)] = [
    (16, "icon_16x16"), (32, "icon_16x16@2x"), (32, "icon_32x32"), (64, "icon_32x32@2x"),
    (128, "icon_128x128"), (256, "icon_128x128@2x"), (256, "icon_256x256"), (512, "icon_256x256@2x"),
    (512, "icon_512x512"), (1024, "icon_512x512@2x")
]
for (px, name) in sizes {
    guard let rep = draw(size: px), let png = rep.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write("falha ao gerar \(name)\n".data(using: .utf8)!); exit(1)
    }
    try png.write(to: iconset.appendingPathComponent("\(name).png"))
}
print(iconset.path)
