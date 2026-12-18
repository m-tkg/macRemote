import Foundation

/// macOS virtual key codes and the mappings iPhone and iPad need to produce them.
public enum MacKeyCode {
  public static let returnKey: UInt16 = 36
  public static let tab: UInt16 = 48
  public static let space: UInt16 = 49
  public static let delete: UInt16 = 51
  public static let escape: UInt16 = 53
  public static let rightCommand: UInt16 = 54
  public static let command: UInt16 = 55
  public static let shift: UInt16 = 56
  public static let capsLock: UInt16 = 57
  public static let option: UInt16 = 58
  public static let control: UInt16 = 59
  public static let rightShift: UInt16 = 60
  public static let rightOption: UInt16 = 61
  public static let rightControl: UInt16 = 62
  public static let eisu: UInt16 = 102
  public static let kana: UInt16 = 104
  public static let home: UInt16 = 115
  public static let pageUp: UInt16 = 116
  public static let forwardDelete: UInt16 = 117
  public static let end: UInt16 = 119
  public static let pageDown: UInt16 = 121
  public static let leftArrow: UInt16 = 123
  public static let rightArrow: UInt16 = 124
  public static let downArrow: UInt16 = 125
  public static let upArrow: UInt16 = 126

  /// CGEventFlags bits for the modifiers, as InputEvent carries them.
  public enum Flag {
    public static let capsLock: UInt64 = 0x0001_0000
    public static let shift: UInt64 = 0x0002_0000
    public static let control: UInt64 = 0x0004_0000
    public static let option: UInt64 = 0x0008_0000
    public static let command: UInt64 = 0x0010_0000
  }

  /// The flag a modifier key sets, or nil for other keys.
  public static func modifierFlag(for code: UInt16) -> UInt64? {
    switch code {
    case command, rightCommand: Flag.command
    case shift, rightShift: Flag.shift
    case option, rightOption: Flag.option
    case control, rightControl: Flag.control
    case capsLock: Flag.capsLock
    default: nil
    }
  }

  private static let unshifted: [Character: UInt16] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19,
    "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28,
    "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
    "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47,
    "`": 50, " ": 49,
  ]

  private static let shifted: [Character: Character] = [
    "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
    "(": "9", ")": "0", "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";",
    "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
  ]

  /// The US-layout key and Shift state that types a character, used for shortcuts like Cmd+C.
  public static func key(for character: Character) -> (code: UInt16, shift: Bool)? {
    if let code = unshifted[character] { return (code, false) }
    if let base = shifted[character], let code = unshifted[base] { return (code, true) }
    let lower = Character(character.lowercased())
    if lower != character, let code = unshifted[lower] { return (code, true) }
    return nil
  }

  /// Maps a USB HID keyboard usage (UIKeyboardHIDUsage) to a macOS virtual key code.
  public static func fromHIDUsage(_ usage: Int) -> UInt16? {
    hidUsageMap[usage]
  }

  private static let hidUsageMap: [Int: UInt16] = {
    var map: [Int: UInt16] = [:]
    // Letters a–z are 0x04–0x1D.
    let letters = Array("abcdefghijklmnopqrstuvwxyz")
    for (offset, letter) in letters.enumerated() { map[0x04 + offset] = unshifted[letter] }
    // Digits 1–9 then 0 are 0x1E–0x27.
    let digits = Array("1234567890")
    for (offset, digit) in digits.enumerated() { map[0x1E + offset] = unshifted[digit] }
    let rest: [Int: UInt16] = [
      0x28: returnKey, 0x29: escape, 0x2A: delete, 0x2B: tab, 0x2C: space,
      0x2D: 27, 0x2E: 24, 0x2F: 33, 0x30: 30, 0x31: 42, 0x32: 42, 0x33: 41, 0x34: 39,
      0x35: 50, 0x36: 43, 0x37: 47, 0x38: 44, 0x39: capsLock,
      0x3A: 122, 0x3B: 120, 0x3C: 99, 0x3D: 118, 0x3E: 96, 0x3F: 97, 0x40: 98, 0x41: 100,
      0x42: 101, 0x43: 109, 0x44: 103, 0x45: 111,
      0x49: 114, 0x4A: home, 0x4B: pageUp, 0x4C: forwardDelete, 0x4D: end, 0x4E: pageDown,
      0x4F: rightArrow, 0x50: leftArrow, 0x51: downArrow, 0x52: upArrow,
      0x53: 71, 0x54: 75, 0x55: 67, 0x56: 78, 0x57: 69, 0x58: 76,
      0x59: 83, 0x5A: 84, 0x5B: 85, 0x5C: 86, 0x5D: 87, 0x5E: 88, 0x5F: 89, 0x60: 91,
      0x61: 92, 0x62: 82, 0x63: 65, 0x64: 10, 0x67: 81,
      0x68: 105, 0x69: 107, 0x6A: 113,
      // JIS: International1 (ro), International3 (yen), LANG1 (kana), LANG2 (eisu).
      0x87: 94, 0x89: 93, 0x90: kana, 0x91: eisu,
      0xE0: control, 0xE1: shift, 0xE2: option, 0xE3: command,
      0xE4: rightControl, 0xE5: rightShift, 0xE6: rightOption, 0xE7: rightCommand,
    ]
    map.merge(rest) { _, new in new }
    return map
  }()
}
