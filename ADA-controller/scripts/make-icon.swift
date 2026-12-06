// make-icon.swift
// ADA-controller 应用图标生成脚本（仅使用 AppKit / CoreGraphics，无外部依赖）。
//
// 用法（在 ADA-controller/ 目录下）：
//   swift scripts/make-icon.swift
//
// 行为：以 1024×1024 设计稿为基准，绘制石墨→蓝渐变圆角方块 + 白色终端/节点
// 字形，生成 16/32/64/128/256/512/1024 像素的 PNG，并写入
// Sources/AdaControllerApp/Assets.xcassets/AppIcon.appiconset/Contents.json。
// 生成结果可提交到仓库，后续无需重复执行；需要调整图标时再运行。

import AppKit
import CoreGraphics
import Foundation

// MARK: - 基本参数

/// 设计稿边长（所有绘制坐标均基于该尺寸，输出时按比例缩放）。
let designSize: CGFloat = 1024
/// 需要输出的像素尺寸（1x/2x 槽位复用同一张图）。
let outputSizes = [16, 32, 64, 128, 256, 512, 1024]

/// 输出目录：脚本所在目录的上一级（工程根）下的资产目录。
let scriptURL = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
let projectRoot = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let outputDirectory = projectRoot
    .appendingPathComponent("Sources/AdaControllerApp/Assets.xcassets/AppIcon.appiconset", isDirectory: true)

// MARK: - 绘制

/// 创建 sRGB 颜色。
func srgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGColor {
    CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [red, green, blue, 1])!
}

/// 在给定上下文（设计稿坐标系 1024×1024，原点左下）中绘制图标。
func drawIcon(in context: CGContext) {
    context.setShouldAntialias(true)
    context.interpolationQuality = .high
    context.saveGState()

    // 1. 圆角方块裁剪区域（留出 macOS 图标惯用的外边距）。
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 185, cornerHeight: 185, transform: nil)
    context.addPath(tilePath)
    context.clip()

    // 2. 石墨 → 蓝 的对角线性渐变。
    let gradient = CGGradient(
        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
        colors: [srgb(0.145, 0.165, 0.196), srgb(0.118, 0.361, 0.949)] as CFArray,
        locations: [0, 1]
    )!
    context.drawLinearGradient(
        gradient,
        start: CGPoint(x: tile.minX, y: tile.maxY),
        end: CGPoint(x: tile.maxX, y: tile.minY),
        options: []
    )
    context.restoreGState()

    // 3. 白色终端窗口字形：外框 + 标题栏圆点 + 提示符 >_。
    let white = srgb(1, 1, 1)
    context.setStrokeColor(white)
    context.setFillColor(white)
    context.setLineWidth(44)
    context.setLineCap(.round)
    context.setLineJoin(.round)

    let terminal = CGRect(x: 272, y: 302, width: 480, height: 420)
    let terminalPath = CGPath(roundedRect: terminal, cornerWidth: 64, cornerHeight: 64, transform: nil)
    context.addPath(terminalPath)
    context.strokePath()

    // 标题栏三个圆点，暗示窗口/节点。
    for index in 0..<3 {
        let dotRadius: CGFloat = 17
        let dotX = terminal.minX + 64 + CGFloat(index) * 56
        let dotY = terminal.maxY - 60
        context.fillEllipse(in: CGRect(x: dotX - dotRadius, y: dotY - dotRadius,
                                       width: dotRadius * 2, height: dotRadius * 2))
    }

    // 提示符 “>”。
    context.move(to: CGPoint(x: 352, y: 472))
    context.addLine(to: CGPoint(x: 432, y: 522))
    context.addLine(to: CGPoint(x: 352, y: 572))
    context.strokePath()

    // 光标下划线 “_”。
    context.move(to: CGPoint(x: 484, y: 472))
    context.addLine(to: CGPoint(x: 610, y: 472))
    context.strokePath()
}

/// 按指定像素尺寸渲染图标并返回 PNG 数据。
func renderPNG(pixelSize: Int) -> Data? {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        return nil
    }
    bitmap.size = NSSize(width: pixelSize, height: pixelSize)
    guard let graphicsContext = NSGraphicsContext(bitmapImageRep: bitmap) else {
        return nil
    }
    let context = graphicsContext.cgContext
    context.scaleBy(x: CGFloat(pixelSize) / designSize, y: CGFloat(pixelSize) / designSize)
    drawIcon(in: context)
    return bitmap.representation(using: .png, properties: [:])
}

// MARK: - 资产清单

/// 资产目录 Contents.json：1x/2x 槽位复用同尺寸 PNG。
let contentsJSON = """
{
  "images" : [
    { "filename" : "icon_16.png", "idiom" : "mac", "scale" : "1x", "size" : "16x16" },
    { "filename" : "icon_32.png", "idiom" : "mac", "scale" : "2x", "size" : "16x16" },
    { "filename" : "icon_32.png", "idiom" : "mac", "scale" : "1x", "size" : "32x32" },
    { "filename" : "icon_64.png", "idiom" : "mac", "scale" : "2x", "size" : "32x32" },
    { "filename" : "icon_128.png", "idiom" : "mac", "scale" : "1x", "size" : "128x128" },
    { "filename" : "icon_256.png", "idiom" : "mac", "scale" : "2x", "size" : "128x128" },
    { "filename" : "icon_256.png", "idiom" : "mac", "scale" : "1x", "size" : "256x256" },
    { "filename" : "icon_512.png", "idiom" : "mac", "scale" : "2x", "size" : "256x256" },
    { "filename" : "icon_512.png", "idiom" : "mac", "scale" : "1x", "size" : "512x512" },
    { "filename" : "icon_1024.png", "idiom" : "mac", "scale" : "2x", "size" : "512x512" }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""

// MARK: - 主流程

do {
    try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)

    for size in outputSizes {
        guard let png = renderPNG(pixelSize: size) else {
            FileHandle.standardError.write(Data("生成 \(size)px 图标失败\n".utf8))
            exit(1)
        }
        let fileURL = outputDirectory.appendingPathComponent("icon_\(size).png")
        try png.write(to: fileURL, options: .atomic)
        print("wrote \(fileURL.path)")
    }

    let contentsURL = outputDirectory.appendingPathComponent("Contents.json")
    try Data(contentsJSON.utf8).write(to: contentsURL, options: .atomic)
    print("wrote \(contentsURL.path)")
} catch {
    FileHandle.standardError.write(Data("图标生成失败：\(error)\n".utf8))
    exit(1)
}
