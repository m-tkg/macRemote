#!/usr/bin/swift
import AppKit
import CoreGraphics
import Foundation

let scriptURL = URL(fileURLWithPath: #filePath).standardizedFileURL
let root = scriptURL.deletingLastPathComponent().deletingLastPathComponent()
let assetCatalog = root.appendingPathComponent("Assets.xcassets")
let iconDirectory = root.appendingPathComponent("Assets.xcassets/AppIcon.appiconset")
let menuDirectory = root.appendingPathComponent("Assets.xcassets/MenuBarIcon.imageset")
try FileManager.default.createDirectory(at: iconDirectory, withIntermediateDirectories: true)
try FileManager.default.createDirectory(at: menuDirectory, withIntermediateDirectories: true)

func squirclePath(in rect: CGRect, exponent: CGFloat = 4.5) -> CGPath {
  let path = CGMutablePath()
  let center = CGPoint(x: rect.midX, y: rect.midY)
  let radiusX = rect.width / 2
  let radiusY = rect.height / 2
  let power = 2 / exponent
  for step in 0...256 {
    let angle = CGFloat(step) * 2 * .pi / 256
    let cosine = cos(angle)
    let sine = sin(angle)
    let point = CGPoint(
      x: center.x + radiusX * (cosine < 0 ? -1 : 1) * pow(abs(cosine), power),
      y: center.y + radiusY * (sine < 0 ? -1 : 1) * pow(abs(sine), power))
    if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
  }
  path.closeSubpath()
  return path
}

func polygon(_ points: [CGPoint]) -> CGPath {
  let path = CGMutablePath()
  guard let first = points.first else { return path }
  path.move(to: first)
  for point in points.dropFirst() { path.addLine(to: point) }
  path.closeSubpath()
  return path
}

func drawLaptop(
  x: CGFloat, baseY: CGFloat, width: CGFloat, template: Bool, isBack: Bool = false,
  context: CGContext
) {
  let frame = CGRect(x: x + 18, y: baseY + 78, width: width - 36, height: 214)
  let framePath = CGPath(roundedRect: frame, cornerWidth: 20, cornerHeight: 20, transform: nil)
  context.addPath(framePath)
  let frameColor = isBack
    ? NSColor(calibratedRed: 0.58, green: 0.68, blue: 0.80, alpha: 1)
    : NSColor(calibratedWhite: 0.96, alpha: 1)
  context.setFillColor(template ? NSColor.black.cgColor : frameColor.cgColor)
  context.fillPath()

  let screen = frame.insetBy(dx: 13, dy: 13)
  let screenPath = CGPath(roundedRect: screen, cornerWidth: 11, cornerHeight: 11, transform: nil)
  if template {
    context.saveGState()
    context.setBlendMode(.clear)
    context.addPath(screenPath)
    context.fillPath()
    context.restoreGState()
  } else {
    context.addPath(screenPath)
    context.setFillColor(
      NSColor(calibratedRed: 0.07, green: 0.20, blue: isBack ? 0.36 : 0.60, alpha: 1).cgColor)
    context.fillPath()
    context.saveGState()
    context.addPath(screenPath)
    context.clip()
    let glow = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(),
      colors: [NSColor(calibratedRed: 0.12, green: isBack ? 0.45 : 0.78,
                        blue: isBack ? 0.60 : 0.86, alpha: 1).cgColor,
               NSColor(calibratedRed: 0.07, green: 0.20,
                       blue: isBack ? 0.36 : 0.60, alpha: 1).cgColor] as CFArray,
      locations: [0, 1])!
    context.drawLinearGradient(
      glow, start: CGPoint(x: screen.minX, y: screen.maxY),
      end: CGPoint(x: screen.maxX, y: screen.minY), options: [])
    context.restoreGState()
  }

  // The keyboard deck is a separate trapezoid, leaving a visible gap between the two Macs.
  let deck = polygon([
    CGPoint(x: x + 5, y: baseY + 30), CGPoint(x: x + width - 5, y: baseY + 30),
    CGPoint(x: x + width - 28, y: baseY + 56), CGPoint(x: x + 28, y: baseY + 56),
  ])
  context.addPath(deck)
  let deckColor = isBack
    ? NSColor(calibratedRed: 0.52, green: 0.62, blue: 0.73, alpha: 1)
    : NSColor(calibratedWhite: 0.91, alpha: 1)
  context.setFillColor(template ? NSColor.black.cgColor : deckColor.cgColor)
  context.fillPath()
  if !template {
    context.setStrokeColor(NSColor(calibratedWhite: 1, alpha: 0.8).cgColor)
    context.setLineWidth(3)
    context.move(to: CGPoint(x: x + 28, y: baseY + 53))
    context.addLine(to: CGPoint(x: x + width - 28, y: baseY + 53))
    context.strokePath()
  }
}

func drawLaptopAt(
  origin: CGPoint, scale: CGFloat, isBack: Bool, template: Bool, context: CGContext
) {
  context.saveGState()
  context.translateBy(x: origin.x, y: origin.y)
  context.scaleBy(x: scale, y: scale)
  drawLaptop(x: 0, baseY: 0, width: 310, template: template, isBack: isBack, context: context)
  context.restoreGState()
}

func render(size: Int, template: Bool) -> Data {
  let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                             bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                             isPlanar: false, colorSpaceName: .deviceRGB,
                             bytesPerRow: 0, bitsPerPixel: 0)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
  let context = NSGraphicsContext.current!.cgContext
  context.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)

  if !template {
    // 824 px body centered in a 1024 px transparent canvas with a smooth superellipse edge.
    let background = squirclePath(in: CGRect(x: 100, y: 100, width: 824, height: 824))
    context.saveGState()
    context.addPath(background)
    context.clip()
    let gradient = CGGradient(
      colorsSpace: CGColorSpaceCreateDeviceRGB(),
      colors: [NSColor(calibratedRed: 0.08, green: 0.17, blue: 0.39, alpha: 1).cgColor,
               NSColor(calibratedRed: 0.12, green: 0.48, blue: 0.62, alpha: 1).cgColor] as CFArray,
      locations: [0, 1])!
    context.drawLinearGradient(
      gradient, start: CGPoint(x: 100, y: 924), end: CGPoint(x: 924, y: 100), options: [])
    context.restoreGState()
  }

  // A smaller, darker Mac sits behind at upper left; the larger foreground Mac sits lower right.
  let rearOrigin = CGPoint(x: 150, y: 500)
  let rearScale: CGFloat = 0.75
  let frontOrigin = CGPoint(x: 430, y: 330)
  let frontScale: CGFloat = 1
  drawLaptopAt(origin: rearOrigin, scale: rearScale, isBack: true,
               template: template, context: context)
  drawLaptopAt(origin: frontOrigin, scale: frontScale, isBack: false,
               template: template, context: context)

  let cableColor = template
    ? NSColor.black.cgColor
    : NSColor(calibratedRed: 1, green: 0.78, blue: 0.35, alpha: 1).cgColor
  let rearPort = CGPoint(x: rearOrigin.x + rearScale * 305, y: rearOrigin.y + rearScale * 43)
  let frontPort = CGPoint(x: frontOrigin.x + 5, y: frontOrigin.y + 43)
  let dx = frontPort.x - rearPort.x
  let dy = frontPort.y - rearPort.y
  let cable = CGMutablePath()
  cable.move(to: rearPort)
  cable.addCurve(
    to: frontPort,
    control1: CGPoint(x: rearPort.x + dx * 0.32, y: rearPort.y + dy * 0.32 - 24),
    control2: CGPoint(x: rearPort.x + dx * 0.68, y: rearPort.y + dy * 0.68 - 24))
  context.addPath(cable)
  context.setStrokeColor(cableColor)
  context.setLineWidth(template ? 36 : (size <= 32 ? 34 : 28))
  context.setLineCap(.round)
  context.strokePath()

  // Short plugs enter the facing side ports on both machines.
  context.setFillColor(cableColor)
  for port in [rearPort, frontPort] {
    let plug = CGRect(x: port.x - 19, y: port.y - 15, width: 38, height: 30)
    context.addPath(CGPath(roundedRect: plug, cornerWidth: 7, cornerHeight: 7, transform: nil))
    context.fillPath()
  }

  NSGraphicsContext.restoreGraphicsState()
  return rep.representation(using: .png, properties: [:])!
}

func write(_ data: Data, to url: URL) throws { try data.write(to: url, options: .atomic) }

let iconSizes = [16, 32, 128, 256, 512]
var renderedPixelSizes: Set<Int> = []
var iconImages: [[String: String]] = []
for logicalSize in iconSizes {
  for size in [logicalSize, logicalSize * 2] where renderedPixelSizes.insert(size).inserted {
    let filename = "AppIcon_\(size).png"
    try write(render(size: size, template: false), to: iconDirectory.appendingPathComponent(filename))
  }
}
for logicalSize in [16, 32, 128, 256, 512] {
  for (scale, pixels) in [("1x", logicalSize), ("2x", logicalSize * 2)] {
    iconImages.append(["filename": "AppIcon_\(pixels).png", "idiom": "mac",
                       "scale": scale, "size": "\(logicalSize)x\(logicalSize)"])
  }
}
let iconContents: [String: Any] = ["images": iconImages, "info": ["author": "xcode", "version": 1]]
try write(JSONSerialization.data(withJSONObject: iconContents, options: [.prettyPrinted, .sortedKeys]),
          to: iconDirectory.appendingPathComponent("Contents.json"))
try write(JSONSerialization.data(withJSONObject: ["info": ["author": "xcode", "version": 1]],
                                 options: [.prettyPrinted, .sortedKeys]),
          to: assetCatalog.appendingPathComponent("Contents.json"))

try write(render(size: 18, template: true), to: menuDirectory.appendingPathComponent("MenuBarIcon_18.png"))
try write(render(size: 36, template: true), to: menuDirectory.appendingPathComponent("MenuBarIcon_36.png"))
let menuContents: [String: Any] = [
  "images": [["filename": "MenuBarIcon_18.png", "idiom": "universal", "scale": "1x"],
             ["filename": "MenuBarIcon_36.png", "idiom": "universal", "scale": "2x"]],
  "info": ["author": "xcode", "version": 1],
  "properties": ["template-rendering-intent": "template"],
]
try write(JSONSerialization.data(withJSONObject: menuContents, options: [.prettyPrinted, .sortedKeys]),
          to: menuDirectory.appendingPathComponent("Contents.json"))
print("Generated AppIcon and MenuBarIcon assets in \(iconDirectory.deletingLastPathComponent().path)")
