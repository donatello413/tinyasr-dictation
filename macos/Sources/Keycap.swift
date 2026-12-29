import SwiftUI

/// A shortcut is a row of physical keys, with one shared press animation.
struct ShortcutPreview: View {
  let settings: Preferences
  let pressed: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    let legends = settings.keyLegends
    let count = CGFloat(legends.count)
    let width = min(114, (196 - (count - 1) * 5) / count)
    HStack(spacing: 5) {
      ForEach(legends.indices, id: \.self) { index in
        Keycap(symbol: legends[index], width: width, pressed: pressed)
      }
    }
    .id(settings.keyName)
    .transition(.opacity)
    .frame(width: 196, height: 110)
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: settings.keyName)
    .animation(
      reduceMotion
        ? nil : (pressed ? .easeOut(duration: 0.07) : .spring(duration: 0.22, bounce: 0.22)),
      value: pressed
    )
    .accessibilityHidden(true)
  }
}

private struct Keycap: View {
  let symbol: String
  let width: CGFloat
  let pressed: Bool
  @Environment(\.colorScheme) private var scheme

  private var dark: Bool { scheme == .dark }
  private var legend: String? {
    switch symbol {
    case "⌥": return "option"
    case "⌃": return "control"
    case "⌘": return "command"
    case "⇧": return "shift"
    default: return nil
    }
  }

  var body: some View {
    let height = width * 0.91
    let depth = width * (pressed ? 0.045 : 0.14)
    let rim = KeyBase()
    let face = RoundedRectangle(cornerRadius: width * 0.17, style: .continuous)
    let ink = dark ? Color.white : Color(red: 0.17, green: 0.16, blue: 0.22)
    let light: [Color] = [
      .init(white: 0.88), .init(white: 0.99), .init(white: 0.72), .init(white: 0.69),
      .init(white: 0.72), .init(white: 0.8), .init(white: 0.71),
    ]
    let graphite: [Color] = [
      .init(white: 0.14), .init(white: 0.22), .init(white: 0.075), .init(white: 0.06),
      .init(white: 0.06), .init(white: 0.105), .init(white: 0.065),
    ]

    ZStack(alignment: .bottom) {
      rim.fill(
        LinearGradient(colors: dark ? graphite : light, startPoint: .leading, endPoint: .trailing)
      )
      .overlay(rim.stroke(.black.opacity(0.12), lineWidth: 0.5))
      .frame(width: width, height: height * 0.83 + depth)
      .shadow(color: .black.opacity(dark ? 0.6 : 0.24), radius: 2, y: 2)
      .shadow(color: .black.opacity(dark ? 0.65 : 0.23), radius: depth * 0.7, y: depth * 0.72)
      face.fill(
        LinearGradient(
          colors: dark
            ? [
              Color(red: 0.27, green: 0.26, blue: 0.31), Color(red: 0.15, green: 0.14, blue: 0.18),
            ]
            : [.white, Color(red: 0.92, green: 0.92, blue: 0.94)],
          startPoint: .topLeading, endPoint: .bottomTrailing)
      )
      .overlay {
        face.strokeBorder(.white.opacity(dark ? 0.22 : 0.9), lineWidth: width * 0.025)
          .blur(radius: width * 0.028).drawingGroup().clipShape(face)
      }
      .overlay {
        face.strokeBorder(
          LinearGradient(
            colors: [.white.opacity(dark ? 0.68 : 1), .white.opacity(0.07)],
            startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.9)
      }
      .overlay {
        VStack(spacing: width * 0.05) {
          Text(symbol).font(.system(size: width * (legend == nil ? 0.4 : 0.28), weight: .regular))
          if width >= 55, let legend {
            Text(legend).font(
              .system(size: width * (legend == "command" ? 0.137 : 0.157), weight: .regular))
          }
        }
        .foregroundStyle(ink)
        .lineLimit(1).minimumScaleFactor(0.6)
        .shadow(color: (dark ? Color.black : .white).opacity(0.8), radius: 0.5, y: 0.7)
      }
      .frame(width: width * 0.92, height: height * 0.85)
      .shadow(color: .black.opacity(0.18), radius: 1.4, y: 1)
      .offset(y: -depth)
    }
    .frame(width: width, height: height, alignment: .bottom)
  }
}

/// A slightly wider foot gives the cap its tapered sides and a fixed contact edge.
private struct KeyBase: Shape {
  func path(in rect: CGRect) -> Path {
    var outline = Path()
    outline.move(to: CGPoint(x: 0.21, y: 0))
    outline.addLine(to: CGPoint(x: 0.79, y: 0))
    outline.addQuadCurve(to: CGPoint(x: 0.95, y: 0.16), control: CGPoint(x: 0.94, y: 0))
    outline.addLine(to: CGPoint(x: 1, y: 0.87))
    outline.addQuadCurve(to: CGPoint(x: 0.88, y: 1), control: CGPoint(x: 1, y: 1))
    outline.addLine(to: CGPoint(x: 0.12, y: 1))
    outline.addQuadCurve(to: CGPoint(x: 0, y: 0.87), control: CGPoint(x: 0, y: 1))
    outline.addLine(to: CGPoint(x: 0.05, y: 0.16))
    outline.addQuadCurve(to: CGPoint(x: 0.21, y: 0), control: CGPoint(x: 0.06, y: 0))
    outline.closeSubpath()
    return outline.applying(CGAffineTransform(scaleX: rect.width, y: rect.height))
  }
}
