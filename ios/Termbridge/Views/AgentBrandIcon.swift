import SwiftUI
import UIKit

/// Renders authentic brand marks matching Android & macOS:
/// - Claude: official Anthropic sunburst vector (`#D97757` / `#FAF9F5`)
/// - Codex: official OpenAI Blossom vector (adaptive light/dark monochrome)
/// - Antigravity (`agy`): official Antigravity icon asset (`AgentIconAntigravity.png`)
/// - Shell: TermBridge rounded-stroke terminal vector (adaptive sage slate)
struct AgentBrandIcon: View {
  let brand: AgentBrand
  let statusDotColor: Color
  let ringBackground: Color
  @Environment(\.colorScheme) private var colorScheme

  init(
    session: SessionInfo,
    statusDotColor: Color,
    ringBackground: Color = Color(.systemBackground)
  ) {
    self.brand = AgentBrand.detect(session: session)
    self.statusDotColor = statusDotColor
    self.ringBackground = ringBackground
  }

  var body: some View {
    ZStack(alignment: .bottomTrailing) {
      badge
        .frame(width: 28, height: 28)

      Circle()
        .fill(statusDotColor)
        .frame(width: 8, height: 8)
        .overlay(Circle().stroke(ringBackground, lineWidth: 1.5))
        .offset(x: 2, y: 2)
    }
    .frame(width: 30, height: 30)
    .accessibilityLabel(brand.accessibilityLabel)
  }

  @ViewBuilder
  private var badge: some View {
    switch brand {
    case .claude:
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(Color(red: 0xD9 / 255.0, green: 0x77 / 255.0, blue: 0x57 / 255.0))
        .overlay(
          SVGVectorShape(
            pathData: AgentBrandPaths.claudePathData,
            viewport: AgentBrandPaths.claudeViewport
          )
          .fill(Color(red: 0xFA / 255.0, green: 0xF9 / 255.0, blue: 0xF5 / 255.0))
          .padding(3)
        )

    case .codex:
      let isDark = colorScheme == .dark
      let bg =
        isDark
        ? Color(red: 0xD4 / 255.0, green: 0xDA / 255.0, blue: 0xD6 / 255.0)
        : Color(red: 0x22 / 255.0, green: 0x26 / 255.0, blue: 0x22 / 255.0)
      let fg =
        isDark
        ? Color(red: 0x16 / 255.0, green: 0x19 / 255.0, blue: 0x17 / 255.0)
        : Color(red: 0xF7 / 255.0, green: 0xF7 / 255.0, blue: 0xF4 / 255.0)
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(bg)
        .overlay(
          SVGVectorShape(
            pathData: AgentBrandPaths.codexPathData,
            viewport: AgentBrandPaths.codexViewport
          )
          .fill(fg)
          .padding(4.5)
        )
        .overlay(
          RoundedRectangle(cornerRadius: 7, style: .continuous)
            .stroke(Color.white.opacity(isDark ? 0.14 : 0.08), lineWidth: 0.5)
        )

    case .antigravity:
      if let image = Self.antigravityImage {
        Image(uiImage: image)
          .resizable()
          .interpolation(.high)
          .scaledToFit()
          .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
      } else {
        RoundedRectangle(cornerRadius: 7, style: .continuous)
          .fill(Color.blue.opacity(0.14))
          .overlay(
            Text("A")
              .font(.system(size: 14, weight: .bold, design: .rounded))
              .foregroundStyle(Color.blue)
          )
      }

    case .shell:
      let isDark = colorScheme == .dark
      let bg =
        isDark
        ? Color(red: 0x2C / 255.0, green: 0x3B / 255.0, blue: 0x30 / 255.0)
        : Color(red: 0xDD / 255.0, green: 0xE8 / 255.0, blue: 0xDF / 255.0)
      let fg =
        isDark
        ? Color(red: 0xA6 / 255.0, green: 0xCB / 255.0, blue: 0xAE / 255.0)
        : Color(red: 0x31 / 255.0, green: 0x5B / 255.0, blue: 0x40 / 255.0)
      RoundedRectangle(cornerRadius: 7, style: .continuous)
        .fill(bg)
        .overlay(
          ShellMarkShape()
            .stroke(fg, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
            .padding(5)
        )
    }
  }

  private static let antigravityImage: UIImage? = {
    guard let url = Bundle.main.url(forResource: "AgentIconAntigravity", withExtension: "png"),
      let data = try? Data(contentsOf: url)
    else { return nil }
    return UIImage(data: data)
  }()
}

private struct SVGVectorShape: Shape {
  let pathData: String
  let viewport: CGSize

  func path(in rect: CGRect) -> Path {
    Path(AgentBrandPaths.cgPath(from: pathData, viewport: viewport, in: rect))
  }
}

/// Exact port of Android `ic_agent_shell.xml` (24x24 viewport).
private struct ShellMarkShape: Shape {
  func path(in rect: CGRect) -> Path {
    var path = Path()
    let sx = rect.width / 24.0
    let sy = rect.height / 24.0
    func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(x: rect.minX + x * sx, y: rect.minY + y * sy)
    }
    let box = CGRect(
      x: rect.minX + 3.0 * sx,
      y: rect.minY + 4.5 * sy,
      width: 18.0 * sx,
      height: 15.0 * sy
    )
    path.addRoundedRect(in: box, cornerSize: CGSize(width: 2.0 * sx, height: 2.0 * sy))
    path.move(to: pt(7, 9))
    path.addLine(to: pt(10, 12))
    path.addLine(to: pt(7, 15))
    path.move(to: pt(13, 15))
    path.addLine(to: pt(17, 15))
    return path
  }
}
