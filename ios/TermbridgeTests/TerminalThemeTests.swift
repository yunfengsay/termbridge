import XCTest

@testable import Termbridge

final class TerminalThemeTests: XCTestCase {
  func testAutoFollowsLightAndDarkSystemAppearance() {
    let light = TerminalThemePreset.auto.resolve(isSystemDark: false)
    XCTAssertEqual(light.preset, .frostedLight)
    XCTAssertFalse(light.isDark)
    XCTAssertEqual(light.background.hexString, "#F7F9FC")

    let dark = TerminalThemePreset.auto.resolve(isSystemDark: true)
    XCTAssertEqual(dark.preset, .mistDark)
    XCTAssertTrue(dark.isDark)
    XCTAssertEqual(dark.background.hexString, "#1E222A")
  }

  func testExplicitPresetsStayFixedRegardlessOfSystemScheme() {
    let paper = TerminalThemePreset.paperWarm.resolve(isSystemDark: true)
    XCTAssertEqual(paper.preset, .paperWarm)
    XCTAssertFalse(paper.isDark)
    XCTAssertEqual(paper.background.hexString, "#F7F3EB")

    let obsidian = TerminalThemePreset.obsidian.resolve(isSystemDark: false)
    XCTAssertEqual(obsidian.preset, .obsidian)
    XCTAssertTrue(obsidian.isDark)
    XCTAssertEqual(obsidian.background.hexString, "#101216")
    XCTAssertEqual(obsidian.appBackgroundRGB.hexString, "#0B0D11")
    XCTAssertEqual(TerminalThemePreset.paperWarm.preferredColorScheme, .light)
    XCTAssertEqual(TerminalThemePreset.obsidian.preferredColorScheme, .dark)
    XCTAssertNil(TerminalThemePreset.auto.preferredColorScheme)
    XCTAssertEqual(paper.agentChatCSSVariables()["--tb-bg"], "#F5EFE4")
  }

  func testWebPayloadIncludesFullAnsi16AndValidJSON() throws {
    for preset in TerminalThemePreset.allCases {
      let resolved = preset.resolve(isSystemDark: preset == .mistDark || preset == .obsidian)
      XCTAssertEqual(resolved.ansi16Hex.count, 16)
      let json = try XCTUnwrap(resolved.jsonString())
      let parsed = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
      )
      XCTAssertEqual(parsed["isDark"] as? Bool, resolved.isDark)
      XCTAssertEqual(parsed["background"] as? String, resolved.background.hexString)
      let xterm = try XCTUnwrap(parsed["xterm"] as? [String: String])
      XCTAssertEqual(xterm["background"], resolved.background.hexString)
      XCTAssertEqual(xterm["foreground"], resolved.foreground.hexString)
      XCTAssertEqual(xterm["brightWhite"], resolved.ansi16Hex[15])
    }
  }

  func testPersistenceRoundTripAndFallback() {
    let suiteName = "TerminalThemeTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suiteName)!
    defer { defaults.removePersistentDomain(forName: suiteName) }

    XCTAssertEqual(TerminalThemePreset.load(from: defaults), .auto)
    TerminalThemePreset.paperWarm.save(to: defaults)
    XCTAssertEqual(TerminalThemePreset.load(from: defaults), .paperWarm)
    defaults.set("invalid-preset", forKey: TerminalThemePreset.defaultsKey)
    XCTAssertEqual(TerminalThemePreset.load(from: defaults), .auto)
  }
}
