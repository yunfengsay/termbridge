import Foundation

/// Latchable terminal modifier state (CTRL / SHIFT / ALT) supporting toggle-on,
/// toggle-off, and multi-modifier combinations with special keys and text input.
struct TerminalKeyModifiers: Equatable, Sendable {
  var control = false
  var alt = false
  var shift = false

  var anyActive: Bool { control || alt || shift }

  /// xterm CSI modifier parameter: `1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (ctrl ? 4 : 0)`.
  /// Returns `nil` when no modifier is active.
  var csiModifierCode: Int? {
    let code = 1 + (shift ? 1 : 0) + (alt ? 2 : 0) + (control ? 4 : 0)
    return code > 1 ? code : nil
  }

  mutating func clear() {
    control = false
    alt = false
    shift = false
  }

  /// Encodes Enter (`\r`), Alt+Enter (`ESC \r`), or CSI-u modified Enter (`ESC [ 13 ; <mod> u`)
  /// when Shift or Ctrl is latched (supported by Codex, Claude, and modern terminal apps).
  func encodeEnter() -> Data {
    if shift || control, let code = csiModifierCode {
      return Data("\u{1b}[13;\(code)u".utf8)
    }
    if alt {
      return Data([0x1b, 0x0d])
    }
    return Data([0x0d])
  }

  /// Encodes Tab (`0x09`) or Back-Tab (`ESC [ Z`) when Shift is latched.
  func encodeTab() -> Data {
    var data = shift ? Data("\u{1b}[Z".utf8) : Data([0x09])
    if alt { data.insert(0x1b, at: 0) }
    return data
  }

  /// Encodes arrow (`A`/`B`/`C`/`D`) and Home/End (`H`/`F`) keys using standard
  /// xterm CSI modifier encoding (`ESC [ 1 ; <mod> <final>`) when modifiers are active.
  func encodeCSI(finalByte: String) -> Data {
    if let code = csiModifierCode {
      return Data("\u{1b}[1;\(code)\(finalByte)".utf8)
    }
    return Data("\u{1b}[\(finalByte)".utf8)
  }

  /// Encodes text or a single key chord with latched SHIFT / CTRL / ALT modifiers.
  /// A single ASCII scalar folds through SHIFT (uppercase / US shifted symbol),
  /// then CTRL (`0x00`..`0x1f`, `0x7f`), then ALT (`0x1b` prefix).
  func encodeText(_ text: String) -> Data {
    var working = text
    if shift, working.unicodeScalars.count == 1, let scalar = working.unicodeScalars.first {
      working = Self.applyShift(to: scalar)
    }

    var data = Data(working.utf8)
    if control, working.unicodeScalars.count == 1, let scalar = working.unicodeScalars.first {
      let value = scalar.value
      if value >= 0x40 && value <= 0x5f {
        data = Data([UInt8(value - 0x40)])
      } else if value >= 0x60 && value <= 0x7f {
        data = Data([UInt8(value - 0x60)])
      } else if value == 0x20 {
        data = Data([0])
      } else if value == 0x3f {
        data = Data([0x7f])
      }
    }
    if alt { data.insert(0x1b, at: 0) }
    return data
  }

  private static func applyShift(to scalar: UnicodeScalar) -> String {
    let value = scalar.value
    if value >= 0x61 && value <= 0x7a, let upper = UnicodeScalar(value - 0x20) {
      return String(upper)
    }
    switch scalar {
    case "1": return "!"
    case "2": return "@"
    case "3": return "#"
    case "4": return "$"
    case "5": return "%"
    case "6": return "^"
    case "7": return "&"
    case "8": return "*"
    case "9": return "("
    case "0": return ")"
    case "-": return "_"
    case "=": return "+"
    case "[": return "{"
    case "]": return "}"
    case "\\": return "|"
    case ";": return ":"
    case "'": return "\""
    case ",": return "<"
    case ".": return ">"
    case "/": return "?"
    case "`": return "~"
    default: return String(scalar)
    }
  }
}
