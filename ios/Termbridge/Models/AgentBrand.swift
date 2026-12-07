import CoreGraphics
import Foundation

enum AgentBrand: String, Equatable, Sendable {
  case claude
  case codex
  case antigravity
  case shell

  var accessibilityLabel: String {
    switch self {
    case .claude: return "Claude Code"
    case .codex: return "Codex"
    case .antigravity: return "Antigravity"
    case .shell: return "Shell"
    }
  }

  static func detect(session: SessionInfo) -> AgentBrand {
    detect(
      agent: session.agent,
      statusApp: session.statusApp,
      command: session.command,
      name: session.name
    )
  }

  static func detect(
    agent: String?,
    statusApp: String?,
    command: String?,
    name: String?
  ) -> AgentBrand {
    let primary = [agent, statusApp, command]
      .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
      .filter { !$0.isEmpty }
    for value in primary {
      if let brand = match(value) { return brand }
    }
    if let name = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !name.isEmpty {
      if let brand = match(name) { return brand }
    }
    return .shell
  }

  private static func match(_ text: String) -> AgentBrand? {
    if text.contains("antigravity") || containsToken(text, "agy") { return .antigravity }
    if text.contains("claude") { return .claude }
    if text.contains("codex") || text.contains("openai") { return .codex }
    return nil
  }

  private static func containsToken(_ text: String, _ token: String) -> Bool {
    if text == token { return true }
    let tokens = text.split { !$0.isLetter && !$0.isNumber }
    return tokens.contains { $0 == token }
  }
}

/// Official brand vector path data shared with Android `ic_agent_claude.xml` & `ic_agent_codex.xml`.
enum AgentBrandPaths {
  /// Anthropic official sunburst mark (`viewport 128x128`).
  static let claudeViewport = CGSize(width: 128, height: 128)
  static let claudePathData =
    "M35.0157,79.6937L53.4322,69.3667L53.7357,68.4622L53.4322,67.9585H52.5215L49.4352,67.7708L38.9115,67.4891L29.8045,67.1136L20.9504,66.6442L18.7243,66.1748L16.6499,63.4053L16.8523,62.044L18.7243,60.7766L21.4058,61.0113L27.3254,61.4337L36.23,62.044L42.6555,62.4195L52.2179,63.4053H53.7357L53.9381,62.795L52.7239,62.044L43.8192,55.8008L33.8521,49.2291L28.6408,45.4269L25.8581,43.5024L24.4415,41.7186L23.8343,37.7756L26.3641,34.9591L29.8045,35.1938L34.1556,38.1042L41.593,43.8779L51.3072,51.0129L52.7239,52.1864L53.3816,51.5292L52.7239,50.4496L47.462,40.9206L41.846,31.2039L39.3163,27.1669L38.2538,21.9096L41.1377,17.9665L42.7567,17.4502L46.6525,17.9665L48.2715,19.3748L50.7001,24.9138L54.5958,33.5978L60.6672,45.4269L62.438,48.9475L63.7535,53.1722H64.3606L64.8666,45.9433L65.7773,37.7756L66.9915,24.3036L68.4588,20.7361L71.3933,18.8115L73.67,19.8911L75.542,22.5667L75.289,24.3036L74.176,31.5324L72.0004,42.8452L70.5837,50.4496H71.3933L72.3546,49.4638L76.1997,44.3942L82.6252,36.3204L85.4585,33.1284L90.9228,27.918H94.9703L97.9048,32.3304L96.5894,36.8837L92.4406,42.1411L89.0002,46.6004L84.0672,53.2095L81.0062,58.5234L81.2807,58.9618L82.0181,58.8989L93.1489,56.505L99.1697,55.4253L106.354,54.2049L109.592,55.707L109.946,57.256L108.681,60.401L100.991,62.2787L91.9853,64.1094L78.5744,67.2664L78.4259,67.3858L78.6012,67.6458L84.649,68.1932L87.2294,68.334H93.5537L105.342,69.2259L108.428,71.2444L110.25,73.7322L109.946,75.6568L105.19,78.0508L98.8155,76.5487L83.8901,72.9812L78.7801,71.7138H78.0717V72.1362L82.3217,76.314L90.1639,83.3551L99.9286,92.4616L100.435,94.7148L99.1697,96.4985L97.8542,96.3108L89.2532,89.8329L85.9139,86.9226L78.4259,80.5856H77.92V81.2428L79.6402,83.7776L88.7978,97.5312L89.2532,101.756L88.5954,103.117L86.2175,103.962L83.6371,103.493L78.2235,95.9352L72.7087,87.4859L68.2564,79.8815L67.7187,80.221L65.0689,108.515L63.8547,109.971L61.0214,111.05L58.6434,109.266L57.3786,106.356L58.6434,100.582L60.1613,93.0719L61.3755,87.1104L62.4886,79.6937L63.1684,77.2161L63.1083,77.0503L62.5653,77.1416L56.9738,84.8103L48.4739,96.3108L41.7448,103.493L40.1258,104.15L37.3431,102.695L37.5961,100.113L39.1645,97.8129L48.4739,85.9838L54.0899,78.6141L57.7094,74.3837L57.6742,73.7718L57.4744,73.7548L32.739,89.8799L28.3373,90.4432L26.4147,88.6594L26.6676,85.7491L27.5783,84.8103L35.0157,79.6937Z"

  /// OpenAI Blossom official mark (`viewport 41x41`).
  static let codexViewport = CGSize(width: 41, height: 41)
  static let codexPathData =
    "M37.5324,16.8707C37.9808,15.5241 38.1363,14.0974 37.9886,12.6859C37.8409,11.2744 37.3934,9.91076 36.676,8.68622C35.6126,6.83404 33.9882,5.3676 32.0373,4.4985C30.0864,3.62941 27.9098,3.40259 25.8215,3.85078C24.8796,2.7893 23.7219,1.94125 22.4257,1.36341C21.1295,0.785575 19.7249,0.491269 18.3058,0.500197C16.1708,0.495044 14.0893,1.16803 12.3614,2.42214C10.6335,3.67624 9.34853,5.44666 8.6917,7.47815C7.30085,7.76286 5.98686,8.3414 4.8377,9.17505C3.68854,10.0087 2.73073,11.0782 2.02839,12.312C0.956464,14.1591 0.498905,16.2988 0.721698,18.4228C0.944492,20.5467 1.83612,22.5449 3.268,24.1293C2.81966,25.4759 2.66413,26.9026 2.81182,28.3141C2.95951,29.7256 3.40701,31.0892 4.12437,32.3138C5.18791,34.1659 6.8123,35.6322 8.76321,36.5013C10.7141,37.3704 12.8907,37.5973 14.9789,37.1492C15.9208,38.2107 17.0786,39.0587 18.3747,39.6366C19.6709,40.2144 21.0755,40.5087 22.4946,40.4998C24.6307,40.5054 26.7133,39.8321 28.4418,38.5772C30.1704,37.3223 31.4556,35.5506 32.1119,33.5179C33.5027,33.2332 34.8167,32.6547 35.9659,31.821C37.115,30.9874 38.0728,29.9178 38.7752,28.684C39.8458,26.8371 40.3023,24.6979 40.0789,22.5748C39.8556,20.4517 38.9639,18.4544 37.5324,16.8707ZM22.4978,37.8849C20.7443,37.8874 19.0459,37.2733 17.6994,36.1501L25.9004,31.4156C26.3003,31.1882 26.5563,30.7424 26.5549,30.2825V19.0542L29.9213,20.998C29.9631,21.0189 29.9867,21.0435 29.9867,21.0902V30.3889C29.9842,32.375 29.1946,34.2791 27.7909,35.6841C26.3872,37.0892 24.4838,37.8806 22.4978,37.8849ZM6.39227,31.0064C5.51397,29.4888 5.19742,27.7107 5.49804,25.9832L13.699,30.7248C14.096,30.9568 14.6103,30.9568 15.0073,30.7248L24.731,25.1103V28.9979C24.7331,29.0375 24.7147,29.0793 24.6829,29.1012L16.6317,33.7497C14.9096,34.7416 12.8643,35.0097 10.9447,34.4954C9.02506,33.9811 7.38785,32.7263 6.39227,31.0064ZM4.29707,13.6194C5.17156,12.0998 6.55279,10.9364 8.19885,10.3327L8.19491,19.808C8.19211,20.2677 8.44893,20.713 8.84863,20.9404L18.5723,26.5542L15.206,28.4979C15.1728,28.5199 15.1307,28.516 15.0924,28.5082L7.04046,23.8557C5.32135,22.8601 4.06716,21.2235 3.55289,19.3046C3.03862,17.3858 3.30624,15.3413 4.29707,13.6194ZM31.955,20.0556L22.2312,14.4411L25.5976,12.4981C25.6308,12.4763 25.6728,12.4801 25.7111,12.4879L33.7631,17.1364C34.9967,17.849 36.0017,18.8982 36.6606,20.1613C37.3194,21.4244 37.6047,22.849 37.4832,24.2684C37.3617,25.6878 36.8382,27.0432 35.9743,28.1759C35.1103,29.3086 33.9415,30.1717 32.6047,30.6641V21.188C32.6085,20.7292 32.353,20.284 31.955,20.0556ZM35.3055,15.0128L27.1045,10.2712C26.7075,10.0396 26.1933,10.0396 25.7963,10.2712L16.0726,15.8858V11.9982C16.0704,11.9585 16.0889,11.9168 16.1207,11.8949L24.1719,7.25025C25.4053,6.53903 26.8158,6.19376 28.2383,6.25482C29.6608,6.31589 31.0364,6.78077 32.2044,7.59508C33.3723,8.40939 34.2842,9.53945 34.8334,10.8531C35.3826,12.1667 35.5464,13.6095 35.3055,15.0128ZM14.2424,21.9419L10.8752,19.9981C10.8334,19.9772 10.8098,19.9525 10.8098,19.9058V10.6071C10.8107,9.18295 11.2173,7.78848 11.9819,6.58696C12.7466,5.38544 13.8377,4.42659 15.1275,3.82264C16.4173,3.21869 17.8524,2.99464 19.2649,3.1767C20.6775,3.35876 22.0089,3.93941 23.1034,4.85067L14.9024,9.58517C14.5026,9.81239 14.2466,10.2577 14.2479,10.7175L14.2424,21.9419ZM16.071,17.9991L20.4018,15.4978L24.7325,17.9975V22.9985L20.4018,25.4983L16.071,22.9985V17.9991Z"

  /// Parses standard SVG path commands (`M/m`, `L/l`, `H/h`, `V/v`, `C/c`, `Z/z`) into a CGPath.
  static func cgPath(from data: String, viewport: CGSize, in rect: CGRect) -> CGPath {
    let mutable = CGMutablePath()
    guard viewport.width > 0, viewport.height > 0, rect.width > 0, rect.height > 0 else {
      return mutable
    }
    let sx = rect.width / viewport.width
    let sy = rect.height / viewport.height
    let tx = rect.minX
    let ty = rect.minY
    func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
      CGPoint(x: tx + x * sx, y: ty + y * sy)
    }

    var scanner = SVGPathScanner(data)
    var current = CGPoint.zero
    var subpathStart = CGPoint.zero
    var command: Character?

    while !scanner.isAtEnd {
      scanner.skipSeparators()
      guard !scanner.isAtEnd else { break }
      if let cmd = scanner.nextCommand() {
        command = cmd
      }
      guard let active = command else { break }
      switch active {
      case "M", "m":
        guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return mutable }
        current = active == "m" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        subpathStart = current
        mutable.move(to: map(current.x, current.y))
        command = active == "m" ? "l" : "L"
      case "L", "l":
        guard let x = scanner.nextNumber(), let y = scanner.nextNumber() else { return mutable }
        current = active == "l" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        mutable.addLine(to: map(current.x, current.y))
      case "H", "h":
        guard let x = scanner.nextNumber() else { return mutable }
        current = CGPoint(x: active == "h" ? current.x + x : x, y: current.y)
        mutable.addLine(to: map(current.x, current.y))
      case "V", "v":
        guard let y = scanner.nextNumber() else { return mutable }
        current = CGPoint(x: current.x, y: active == "v" ? current.y + y : y)
        mutable.addLine(to: map(current.x, current.y))
      case "C", "c":
        guard let x1 = scanner.nextNumber(), let y1 = scanner.nextNumber(),
          let x2 = scanner.nextNumber(), let y2 = scanner.nextNumber(),
          let x = scanner.nextNumber(), let y = scanner.nextNumber()
        else { return mutable }
        let p1 = active == "c" ? CGPoint(x: current.x + x1, y: current.y + y1) : CGPoint(x: x1, y: y1)
        let p2 = active == "c" ? CGPoint(x: current.x + x2, y: current.y + y2) : CGPoint(x: x2, y: y2)
        let end = active == "c" ? CGPoint(x: current.x + x, y: current.y + y) : CGPoint(x: x, y: y)
        mutable.addCurve(to: map(end.x, end.y), control1: map(p1.x, p1.y), control2: map(p2.x, p2.y))
        current = end
      case "Z", "z":
        mutable.closeSubpath()
        current = subpathStart
        command = nil
      default:
        return mutable
      }
    }
    return mutable
  }
}

private struct SVGPathScanner {
  private let scalars: [UnicodeScalar]
  private var index: Int = 0

  init(_ text: String) {
    self.scalars = Array(text.unicodeScalars)
  }

  var isAtEnd: Bool { index >= scalars.count }

  mutating func skipSeparators() {
    while index < scalars.count {
      let s = scalars[index]
      if s == " " || s == "," || s == "\n" || s == "\r" || s == "\t" {
        index += 1
      } else {
        break
      }
    }
  }

  mutating func nextCommand() -> Character? {
    guard index < scalars.count else { return nil }
    let s = scalars[index]
    if (s.value >= 0x41 && s.value <= 0x5A) || (s.value >= 0x61 && s.value <= 0x7A) {
      index += 1
      return Character(s)
    }
    return nil
  }

  mutating func nextNumber() -> CGFloat? {
    skipSeparators()
    guard index < scalars.count else { return nil }
    let start = index
    if scalars[index] == "+" || scalars[index] == "-" {
      index += 1
    }
    var hasDot = false
    var hasExp = false
    while index < scalars.count {
      let s = scalars[index]
      if s.value >= 0x30 && s.value <= 0x39 {
        index += 1
      } else if s == "." && !hasDot && !hasExp {
        hasDot = true
        index += 1
      } else if (s == "e" || s == "E") && !hasExp {
        hasExp = true
        index += 1
        if index < scalars.count && (scalars[index] == "+" || scalars[index] == "-") {
          index += 1
        }
      } else {
        break
      }
    }
    guard index > start else { return nil }
    let token = String(String.UnicodeScalarView(scalars[start..<index]))
    return Double(token).map { CGFloat($0) }
  }
}
