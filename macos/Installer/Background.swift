import AppKit
import Foundation

// All layout coordinates use Finder points measured from the top left.
func color(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
  NSColor(
    srgbRed: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
    blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func label(
  _ text: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ weight: NSFont.Weight,
  _ ink: NSColor, centered: Bool = false
) {
  let attr: [NSAttributedString.Key: Any] = [
    .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: ink,
  ]
  let width = text.size(withAttributes: attr).width
  text.draw(at: NSPoint(x: centered ? x - width / 2 : x, y: y), withAttributes: attr)
}

func capsule(_ rect: NSRect, _ radius: CGFloat, _ ink: NSColor) {
  ink.setFill()
  NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
}

func line(_ points: [NSPoint], _ width: CGFloat, _ ink: NSColor) {
  let p = NSBezierPath()
  p.lineWidth = width
  p.lineCapStyle = .round
  p.lineJoinStyle = .round
  p.move(to: points[0])
  for pt in points.dropFirst() { p.line(to: pt) }
  ink.setStroke()
  p.stroke()
}

func bitmap(_ width: Int, _ height: Int, _ scale: Int, _ draw: () -> Void) -> NSBitmapImageRep {
  let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: width * scale,
    pixelsHigh: height * scale, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
    isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
  let context = NSGraphicsContext(bitmapImageRep: rep)!
  NSGraphicsContext.saveGraphicsState()
  NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
  context.cgContext.translateBy(x: 0, y: CGFloat(height * scale))
  context.cgContext.scaleBy(x: CGFloat(scale), y: -CGFloat(scale))
  draw()
  NSGraphicsContext.restoreGraphicsState()
  rep.size = NSSize(width: width, height: height)
  return rep
}
func artwork() {
  let ink = color(0x122641)
  let accent = color(0x493BDD)
  let canvas = NSRect(x: 0, y: 0, width: 680, height: 500)
  NSGradient(colors: [color(0xDCF8F6), color(0xF0F4FF), color(0xE6E2FF)])!.draw(
    in: canvas, angle: 15)
  // Nested contours at both edges echo the recording waveform.
  for side in [0, 1] {
    for n in 0...21 {
      let offset = CGFloat(n) * 5
      let path = NSBezierPath()
      func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint {
        NSPoint(x: side == 0 ? x : 680 - x, y: y)
      }
      path.move(to: pt(-12, 203 + offset * 1.7))
      path.curve(
        to: pt(64 + offset, -12),
        controlPoint1: pt(115 + offset, 141 + offset * 0.4),
        controlPoint2: pt(-35 + offset * 1.6, 85 - offset))
      path.lineWidth = 1
      color(side == 0 ? 0x089796 : 0x6752E6, 0.15).setStroke()
      path.stroke()
    }
  }
  label("TinyASR Dictation", 340, 15, 30, .bold, ink, centered: true)
  label("Перетащите приложение в папку «Программы»", 340, 58, 16, .medium, ink, centered: true)
  for cx: CGFloat in [162, 518] {
    capsule(NSRect(x: cx - 68, y: 92, width: 136, height: 112), 30, color(0xFFFFFF, 0.64))
  }
  // Waveform leading into a drag arrow, under the actual Finder icons.
  let peaks: [CGFloat] = [5, 10, 17, 29, 49, 27, 14, 31, 44, 24, 11, 6]
  for (i, h) in peaks.enumerated() {
    let ink = color(0x008F9B).blended(withFraction: CGFloat(i) / 11, of: accent)!
    capsule(NSRect(x: 269 + CGFloat(i * 7), y: 148 - h / 2, width: 4, height: h), 2, ink)
  }
  line([NSPoint(x: 357, y: 148), NSPoint(x: 408, y: 148)], 4, accent)
  line([NSPoint(x: 395, y: 135), NSPoint(x: 408, y: 148), NSPoint(x: 395, y: 161)], 4, accent)
  // Leave the file name to Finder so it stays legible at different icon sizes.
  for x: CGFloat in [72, 430] {
    capsule(NSRect(x: x, y: 287, width: 178, height: 1.5), 0.75, color(0x536895, 0.24))
  }
  capsule(NSRect(x: 280, y: 232, width: 120, height: 104), 24, color(0xFFFFFF, 0.60))
}

let output = URL(fileURLWithPath: CommandLine.arguments[1])
let sizes = [1, 2].map { bitmap(680, 500, $0, artwork) }
let tiff = NSBitmapImageRep.representationOfImageReps(
  in: sizes, using: .tiff,
  properties: [.compressionMethod: NSBitmapImageRep.TIFFCompression.lzw.rawValue])!
try tiff.write(to: output)
