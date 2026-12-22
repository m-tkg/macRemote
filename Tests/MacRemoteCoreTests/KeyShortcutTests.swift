import XCTest

@testable import MacRemote
@testable import MacRemoteCore

final class KeyShortcutTests: XCTestCase {
  func testControlSpacePressesModifierThenKeyAndReleasesInReverse() {
    let shortcut = KeyShortcut(keyCode: MacKeyCode.space, modifiers: MacKeyCode.Flag.control)
    XCTAssertEqual(shortcut.title, "⌃Space")
    XCTAssertEqual(shortcut.inputEvents(timestamp: 5), [
      .flagsChanged(timestamp: 5, code: MacKeyCode.control, isDown: true, flags: MacKeyCode.Flag.control),
      .key(timestamp: 5, code: MacKeyCode.space, isDown: true, flags: MacKeyCode.Flag.control, isRepeat: false),
      .key(timestamp: 5, code: MacKeyCode.space, isDown: false, flags: MacKeyCode.Flag.control, isRepeat: false),
      .flagsChanged(timestamp: 5, code: MacKeyCode.control, isDown: false, flags: 0),
    ])
  }

  func testSeveralModifiersFollowMenuOrderAndOtherBitsAreDropped() {
    let shortcut = KeyShortcut(
      keyCode: 21,
      modifiers: MacKeyCode.Flag.command | MacKeyCode.Flag.shift | MacKeyCode.Flag.capsLock)
    XCTAssertEqual(shortcut.modifiers, MacKeyCode.Flag.command | MacKeyCode.Flag.shift)
    XCTAssertEqual(shortcut.title, "⇧⌘4")
    let events = shortcut.inputEvents(timestamp: 1)
    XCTAssertEqual(events.count, 6)
    XCTAssertEqual(events.first, .flagsChanged(
      timestamp: 1, code: MacKeyCode.shift, isDown: true, flags: MacKeyCode.Flag.shift))
    XCTAssertEqual(events.last, .flagsChanged(
      timestamp: 1, code: MacKeyCode.shift, isDown: false, flags: 0))
  }

  func testKeyListHasUniqueCodesAndExcludesModifiers() {
    let codes = KeyShortcut.keys.map(\.code)
    XCTAssertEqual(Set(codes).count, codes.count)
    XCTAssertFalse(KeyShortcut.isRegistrable(keyCode: MacKeyCode.command))
    XCTAssertTrue(KeyShortcut.isRegistrable(keyCode: 122))
    XCTAssertEqual(KeyShortcut.label(forKeyCode: 122), "F1")
    XCTAssertEqual(KeyShortcut.label(forKeyCode: 0), "A")
  }

  func testSettingsKeepShortcutsAndRejectDuplicates() throws {
    let suite = "com.mtkg.macRemote.tests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    XCTAssertTrue(settings.keyShortcuts.isEmpty)
    let controlSpace = KeyShortcut(keyCode: MacKeyCode.space, modifiers: MacKeyCode.Flag.control)
    XCTAssertTrue(settings.addKeyShortcut(controlSpace))
    XCTAssertFalse(settings.addKeyShortcut(
      KeyShortcut(keyCode: MacKeyCode.space, modifiers: MacKeyCode.Flag.control)))
    XCTAssertEqual(AppSettings(defaults: defaults).keyShortcuts, [controlSpace])

    for code in KeyShortcut.keys.map(\.code).prefix(20) {
      settings.addKeyShortcut(KeyShortcut(keyCode: code, modifiers: MacKeyCode.Flag.command))
    }
    XCTAssertEqual(settings.keyShortcuts.count, AppSettings.maximumKeyShortcuts)
  }

  func testAlwaysShowControlsInFullScreenDefaultsOffAndPersists() throws {
    let suite = "com.mtkg.macRemote.tests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let settings = AppSettings(defaults: defaults)
    XCTAssertFalse(settings.alwaysShowControlsInFullScreen)
    settings.alwaysShowControlsInFullScreen = true
    XCTAssertTrue(AppSettings(defaults: defaults).alwaysShowControlsInFullScreen)
  }

  func testInvalidSavedShortcutsAreDropped() {
    let data = KeyShortcut.encodeList([
      KeyShortcut(keyCode: MacKeyCode.command, modifiers: 0),
      KeyShortcut(keyCode: MacKeyCode.tab, modifiers: MacKeyCode.Flag.command),
    ])
    XCTAssertEqual(KeyShortcut.decodeList(data).map(\.keyCode), [MacKeyCode.tab])
    XCTAssertTrue(KeyShortcut.decodeList(Data("broken".utf8)).isEmpty)
    XCTAssertTrue(KeyShortcut.decodeList(nil).isEmpty)
  }
}
