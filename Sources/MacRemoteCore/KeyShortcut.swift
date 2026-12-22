import Foundation

/// A key combination the user registers to send to the remote Mac with one click.
/// It reaches the remote even when this Mac reserves the combination, such as Control-Space.
public struct KeyShortcut: Codable, Equatable, Hashable, Identifiable, Sendable {
  public var id: UUID
  public var keyCode: UInt16
  /// Only the Command, Option, Control and Shift bits of `MacKeyCode.Flag`.
  public var modifiers: UInt64

  public static let modifierMask =
    MacKeyCode.Flag.command | MacKeyCode.Flag.option | MacKeyCode.Flag.control
    | MacKeyCode.Flag.shift

  public init(id: UUID = UUID(), keyCode: UInt16, modifiers: UInt64) {
    self.id = id
    self.keyCode = keyCode
    self.modifiers = modifiers & Self.modifierMask
  }

  /// Modifier keys in the order macOS menus show them, with the left key code of each.
  public static let modifierKeys: [(flag: UInt64, code: UInt16, symbol: String)] = [
    (MacKeyCode.Flag.control, MacKeyCode.control, "⌃"),
    (MacKeyCode.Flag.option, MacKeyCode.option, "⌥"),
    (MacKeyCode.Flag.shift, MacKeyCode.shift, "⇧"),
    (MacKeyCode.Flag.command, MacKeyCode.command, "⌘"),
  ]

  /// Keys that can be registered, with the label shown for each (US layout).
  public static let keys: [(code: UInt16, label: String)] = {
    var keys: [(UInt16, String)] = [
      (MacKeyCode.space, "Space"), (MacKeyCode.returnKey, "Return"), (MacKeyCode.tab, "Tab"),
      (MacKeyCode.escape, "Esc"), (MacKeyCode.delete, "Delete"),
      (MacKeyCode.forwardDelete, "⌦"), (MacKeyCode.leftArrow, "←"),
      (MacKeyCode.rightArrow, "→"), (MacKeyCode.upArrow, "↑"), (MacKeyCode.downArrow, "↓"),
      (MacKeyCode.home, "Home"), (MacKeyCode.end, "End"), (MacKeyCode.pageUp, "Page Up"),
      (MacKeyCode.pageDown, "Page Down"), (MacKeyCode.eisu, "英数"), (MacKeyCode.kana, "かな"),
    ]
    for character in "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./`" {
      if let key = MacKeyCode.key(for: character), !key.shift {
        keys.append((key.code, character.uppercased()))
      }
    }
    let functionCodes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
    for (index, code) in functionCodes.enumerated() { keys.append((code, "F\(index + 1)")) }
    return keys
  }()

  public static func label(forKeyCode code: UInt16) -> String {
    keys.first { $0.code == code }?.label ?? "#\(code)"
  }

  /// Whether the key can be registered. Modifier keys alone cannot.
  public static func isRegistrable(keyCode: UInt16) -> Bool {
    keys.contains { $0.code == keyCode }
  }

  /// For example "⌃Space" or "⇧⌘4".
  public var title: String {
    Self.modifierKeys.filter { modifiers & $0.flag != 0 }.map(\.symbol).joined()
      + Self.label(forKeyCode: keyCode)
  }

  /// Presses the modifiers, then the key, and releases them in reverse order.
  public func inputEvents(timestamp: UInt64) -> [InputEvent] {
    let held = Self.modifierKeys.filter { modifiers & $0.flag != 0 }
    var events: [InputEvent] = []
    var flags: UInt64 = 0
    for modifier in held {
      flags |= modifier.flag
      events.append(.flagsChanged(timestamp: timestamp, code: modifier.code, isDown: true, flags: flags))
    }
    events.append(.key(timestamp: timestamp, code: keyCode, isDown: true, flags: flags, isRepeat: false))
    events.append(.key(timestamp: timestamp, code: keyCode, isDown: false, flags: flags, isRepeat: false))
    for modifier in held.reversed() {
      flags &= ~modifier.flag
      events.append(.flagsChanged(timestamp: timestamp, code: modifier.code, isDown: false, flags: flags))
    }
    return events
  }

  /// Decodes the saved list, dropping entries that are no longer valid.
  public static func decodeList(_ data: Data?) -> [KeyShortcut] {
    guard let data, let list = try? JSONDecoder().decode([KeyShortcut].self, from: data) else {
      return []
    }
    return list.filter { isRegistrable(keyCode: $0.keyCode) }
  }

  public static func encodeList(_ list: [KeyShortcut]) -> Data {
    (try? JSONEncoder().encode(list)) ?? Data()
  }
}
