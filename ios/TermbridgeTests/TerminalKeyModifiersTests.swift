import XCTest
@testable import Termbridge

final class TerminalKeyModifiersTests: XCTestCase {
  func testPlainKeysWithoutModifiers() {
    let mods = TerminalKeyModifiers()
    XCTAssertFalse(mods.anyActive)
    XCTAssertNil(mods.csiModifierCode)
    XCTAssertEqual(mods.encodeTab(), Data([0x09]))
    XCTAssertEqual(mods.encodeEnter(), Data([0x0d]))
    XCTAssertEqual(mods.encodeCSI(finalByte: "A"), Data("\u{1b}[A".utf8))
    XCTAssertEqual(mods.encodeCSI(finalByte: "H"), Data("\u{1b}[H".utf8))
    XCTAssertEqual(mods.encodeText("hello"), Data("hello".utf8))
  }

  func testShiftTabSendsBackTab() {
    var mods = TerminalKeyModifiers(shift: true)
    XCTAssertEqual(mods.encodeTab(), Data("\u{1b}[Z".utf8))

    mods.alt = true
    XCTAssertEqual(mods.encodeTab(), Data("\u{1b}\u{1b}[Z".utf8))

    mods.shift = false
    XCTAssertEqual(mods.encodeTab(), Data([0x1b, 0x09]))
  }

  func testEnterKeyModifierCombinations() {
    XCTAssertEqual(TerminalKeyModifiers().encodeEnter(), Data([0x0d]))
    XCTAssertEqual(TerminalKeyModifiers(alt: true).encodeEnter(), Data([0x1b, 0x0d]))
    XCTAssertEqual(TerminalKeyModifiers(shift: true).encodeEnter(), Data("\u{1b}[13;2u".utf8))
    XCTAssertEqual(TerminalKeyModifiers(control: true).encodeEnter(), Data("\u{1b}[13;5u".utf8))
    XCTAssertEqual(TerminalKeyModifiers(control: true, shift: true).encodeEnter(), Data("\u{1b}[13;6u".utf8))
  }

  func testCSIMultiModifierCombinations() {
    XCTAssertEqual(
      TerminalKeyModifiers(shift: true).encodeCSI(finalByte: "A"),
      Data("\u{1b}[1;2A".utf8))
    XCTAssertEqual(
      TerminalKeyModifiers(alt: true).encodeCSI(finalByte: "C"),
      Data("\u{1b}[1;3C".utf8))
    XCTAssertEqual(
      TerminalKeyModifiers(alt: true, shift: true).encodeCSI(finalByte: "B"),
      Data("\u{1b}[1;4B".utf8))
    XCTAssertEqual(
      TerminalKeyModifiers(control: true).encodeCSI(finalByte: "D"),
      Data("\u{1b}[1;5D".utf8))
    XCTAssertEqual(
      TerminalKeyModifiers(control: true, shift: true).encodeCSI(finalByte: "D"),
      Data("\u{1b}[1;6D".utf8))
    XCTAssertEqual(
      TerminalKeyModifiers(control: true, alt: true, shift: true).encodeCSI(finalByte: "F"),
      Data("\u{1b}[1;8F".utf8))
  }

  func testShiftAndControlTextEncoding() {
    XCTAssertEqual(TerminalKeyModifiers(shift: true).encodeText("a"), Data("A".utf8))
    XCTAssertEqual(TerminalKeyModifiers(shift: true).encodeText("1"), Data("!".utf8))
    XCTAssertEqual(TerminalKeyModifiers(shift: true).encodeText("hello"), Data("hello".utf8))

    XCTAssertEqual(TerminalKeyModifiers(control: true).encodeText("c"), Data([0x03]))
    XCTAssertEqual(TerminalKeyModifiers(control: true, shift: true).encodeText("-"), Data([0x1f]))
    XCTAssertEqual(TerminalKeyModifiers(alt: true, shift: true).encodeText("f"), Data([0x1b, 0x46]))
  }

  func testToggleCancelAndClear() {
    var mods = TerminalKeyModifiers()
    mods.shift.toggle()
    XCTAssertTrue(mods.shift)
    XCTAssertTrue(mods.anyActive)

    // Pressing Shift a second time cancels it.
    mods.shift.toggle()
    XCTAssertFalse(mods.shift)
    XCTAssertFalse(mods.anyActive)

    mods.control = true
    mods.shift = true
    mods.alt = true
    mods.clear()
    XCTAssertFalse(mods.anyActive)
  }
}
