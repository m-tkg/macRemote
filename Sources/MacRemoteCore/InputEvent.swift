import CoreGraphics
import Foundation

/// Main-only shortcuts handled by the macRemote window.
public enum MainInputShortcut {
  /// macOS virtual key codes for comma, F, and I.
  public static func isLocalControlCommand(keyCode: UInt16) -> Bool {
    keyCode == 43 || keyCode == 3 || keyCode == 34
  }

  /// Returns whether a key event should be forwarded to the connected peer.
  public static func shouldForwardKey(
    keyCode: UInt16, isDown _: Bool, controlDown: Bool, commandDown: Bool
  ) -> Bool {
    !(controlDown && commandDown && isLocalControlCommand(keyCode: keyCode))
  }
}

/// A validated input event sent from Main to Secondary.
public enum InputEvent: Equatable {
  /// Whether the key is the JIS Eisu (102) or Kana (104) key, which switch the input mode.
  public static func isInputModeKey(_ code: UInt16) -> Bool {
    code == 102 || code == 104
  }

  public static func shouldSynthesizeInputModeKeyPressOnKeyUp(
    code: UInt16, wasForwardedDown: Bool, wasReleasedBeforeKeyUp: Bool
  ) -> Bool {
    isInputModeKey(code) && !wasForwardedDown && !wasReleasedBeforeKeyUp
  }

  case key(timestamp: UInt64, code: UInt16, isDown: Bool, flags: UInt64, isRepeat: Bool)
  case flagsChanged(timestamp: UInt64, code: UInt16, isDown: Bool, flags: UInt64)
  case pointer(
    timestamp: UInt64, kind: PointerKind, x: UInt32, y: UInt32,
    button: UInt8, clickCount: UInt8)
  case scroll(
    timestamp: UInt64, deltaX: Int32, deltaY: Int32, isPrecise: Bool,
    phase: UInt8, momentumPhase: UInt8)
  case allKeysUp(timestamp: UInt64)
  /// Text typed with a software keyboard, inserted on Secondary as Unicode characters.
  case text(timestamp: UInt64, String)

  /// The most UTF-8 bytes one text event may carry.
  public static let maximumTextBytes = 1024

  /// Whether a string can travel in one text event: bounded, nonempty, and free of controls.
  public static func isValidText(_ text: String) -> Bool {
    let byteCount = text.utf8.count
    return byteCount > 0 && byteCount <= maximumTextBytes
      && !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }

  /// Splits text into valid text events, dropping control characters.
  public static func textEvents(_ text: String, timestamp: UInt64) -> [InputEvent] {
    var events: [InputEvent] = []
    var chunk = ""
    for character in text {
      guard !character.unicodeScalars.contains(where: {
        CharacterSet.controlCharacters.contains($0)
      }) else { continue }
      if chunk.utf8.count + String(character).utf8.count > maximumTextBytes {
        events.append(.text(timestamp: timestamp, chunk))
        chunk = ""
      }
      chunk.append(character)
    }
    if !chunk.isEmpty, isValidText(chunk) { events.append(.text(timestamp: timestamp, chunk)) }
    return events
  }

  public enum PointerKind: UInt8, Equatable {
    case move = 0
    case leftDown = 1
    case leftUp = 2
    case rightDown = 3
    case rightUp = 4
    case otherDown = 5
    case otherUp = 6
    case leftDrag = 7
    case rightDrag = 8
    case otherDrag = 9
  }

  public static let allowedModifierFlags: UInt64 = 0x00ff_0000
  public static let validScrollPhases: Set<UInt8> = [0, 1, 2, 4, 8, 128]

  public var timestamp: UInt64 {
    switch self {
    case .key(let timestamp, _, _, _, _), .flagsChanged(let timestamp, _, _, _),
      .pointer(let timestamp, _, _, _, _, _),
      .scroll(let timestamp, _, _, _, _, _), .allKeysUp(let timestamp),
      .text(let timestamp, _):
      return timestamp
    }
  }

  /// Encodes one fixed-layout input packet.
  public var encoded: Data {
    var data = Data()
    switch self {
    case .key(let time, let code, let down, let flags, let repeatKey):
      data.append(0)
      data.appendUInt64(time)
      data.appendBE(code)
      data.append(down ? 1 : 0)
      data.appendUInt64(flags)
      data.append(repeatKey ? 1 : 0)
    case .flagsChanged(let time, let code, let down, let flags):
      data.append(4)
      data.appendUInt64(time)
      data.appendBE(code)
      data.append(down ? 1 : 0)
      data.appendUInt64(flags & Self.allowedModifierFlags)
    case .pointer(let time, let kind, let x, let y, let button, let clicks):
      data.append(1)
      data.appendUInt64(time)
      data.append(kind.rawValue)
      data.appendBE(x)
      data.appendBE(y)
      data.append(button)
      data.append(clicks)
    case .scroll(let time, let dx, let dy, let precise, let phase, let momentum):
      data.append(2)
      data.appendUInt64(time)
      data.append(precise ? 1 : 0)
      data.appendBE(UInt32(bitPattern: dx))
      data.appendBE(UInt32(bitPattern: dy))
      data.append(phase)
      data.append(momentum)
    case .allKeysUp(let time):
      data.append(3)
      data.appendUInt64(time)
    case .text(let time, let text):
      let bytes = Data(text.utf8)
      data.append(5)
      data.appendUInt64(time)
      data.appendBE(UInt16(clamping: bytes.count))
      data.append(bytes)
    }
    return data
  }

  /// Decodes a packet and rejects unknown types, malformed lengths, and invalid values.
  public static func decode(_ data: Data) throws -> InputEvent {
    let bytes = [UInt8](data)
    guard let type = bytes.first else { throw RemoteError.invalidRecord }
    switch type {
    case 0 where bytes.count == 21:
      guard bytes[11] <= 1, bytes[20] <= 1 else { throw RemoteError.invalidRecord }
      let code = read16(bytes, 9)
      guard code <= 255, !(54...63).contains(code),
        read64(bytes, 12) & ~Self.allowedModifierFlags == 0
      else {
        throw RemoteError.invalidRecord
      }
      return .key(
        timestamp: read64(bytes, 1), code: code, isDown: bytes[11] == 1,
        flags: read64(bytes, 12), isRepeat: bytes[20] == 1)
    case 1 where bytes.count == 20:
      guard let kind = PointerKind(rawValue: bytes[9]), bytes[18] <= 31, bytes[19] <= 31,
        read32(bytes, 10) < 16384, read32(bytes, 14) < 16384
      else {
        throw RemoteError.invalidRecord
      }
      let button = bytes[18]
      let buttonMatches =
        (kind == .leftDown || kind == .leftUp || kind == .leftDrag)
        ? button == 0
        : (kind == .rightDown || kind == .rightUp || kind == .rightDrag)
          ? button == 1
          : kind == .move
            ? button == 0
            : (kind == .otherDown || kind == .otherUp || kind == .otherDrag) && button >= 2
      guard buttonMatches else {
        throw RemoteError.invalidRecord
      }
      return .pointer(
        timestamp: read64(bytes, 1), kind: kind,
        x: read32(bytes, 10), y: read32(bytes, 14), button: button, clickCount: bytes[19])
    case 4 where bytes.count == 20:
      let code = read16(bytes, 9)
      guard (54...63).contains(code), bytes[11] <= 1,
        read64(bytes, 12) & ~Self.allowedModifierFlags == 0
      else { throw RemoteError.invalidRecord }
      return .flagsChanged(
        timestamp: read64(bytes, 1), code: code, isDown: bytes[11] == 1,
        flags: read64(bytes, 12))
    case 2 where bytes.count == 20:
      guard bytes[9] <= 1, Self.validScrollPhases.contains(bytes[18]),
        (0...3).contains(bytes[19])
      else { throw RemoteError.invalidRecord }
      return .scroll(
        timestamp: read64(bytes, 1), deltaX: Int32(bitPattern: read32(bytes, 10)),
        deltaY: Int32(bitPattern: read32(bytes, 14)), isPrecise: bytes[9] == 1,
        phase: bytes[18], momentumPhase: bytes[19])
    case 3 where bytes.count == 9:
      return .allKeysUp(timestamp: read64(bytes, 1))
    case 5 where bytes.count >= 11:
      let length = Int(read16(bytes, 9))
      guard bytes.count == 11 + length,
        let text = String(bytes: bytes[11...], encoding: .utf8), isValidText(text)
      else { throw RemoteError.invalidRecord }
      return .text(timestamp: read64(bytes, 1), text)
    default:
      throw RemoteError.invalidRecord
    }
  }
}

public struct InputModeKeySynthesisState {
  private var releasedBeforeKeyUp: Set<UInt16> = []

  public init() {}

  public mutating func keyDown(_ code: UInt16) {
    releasedBeforeKeyUp.remove(code)
  }

  public mutating func markReleasedBeforeKeyUp(_ code: UInt16) {
    if InputEvent.isInputModeKey(code) { releasedBeforeKeyUp.insert(code) }
  }

  public mutating func shouldSynthesizePressOnKeyUp(
    code: UInt16, wasForwardedDown: Bool
  ) -> Bool {
    let wasReleased = releasedBeforeKeyUp.remove(code) != nil
    return InputEvent.shouldSynthesizeInputModeKeyPressOnKeyUp(
      code: code, wasForwardedDown: wasForwardedDown,
      wasReleasedBeforeKeyUp: wasReleased)
  }
}

/// Maps points in an aspect-fit view to remote pixels, excluding letterbox bars.
public struct InputCoordinateMapper: Equatable {
  public let pixelWidth: UInt32
  public let pixelHeight: UInt32
  public let scale: UInt8
  public let originX: Double
  public let originY: Double

  public init(
    pixelWidth: UInt32, pixelHeight: UInt32, scale: UInt8,
    originX: Double, originY: Double
  ) throws {
    guard pixelWidth > 0, pixelHeight > 0, pixelWidth <= 16384, pixelHeight <= 16384,
      scale == 1 || scale == 2, originX.isFinite, originY.isFinite
    else { throw RemoteError.invalidRecord }
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
    self.scale = scale
    self.originX = originX
    self.originY = originY
  }

  public func pixelPoint(
    x: Double, y: Double, view: CGRect, clampToContent: Bool = false
  ) -> (UInt32, UInt32)? {
    let viewWidth = Double(view.size.width)
    let viewHeight = Double(view.size.height)
    let viewLeft = Double(view.origin.x)
    let viewTop = Double(view.origin.y)
    guard viewWidth > 0, viewHeight > 0 else { return nil }
    let factor = min(viewWidth / Double(pixelWidth), viewHeight / Double(pixelHeight))
    let drawnWidth = Double(pixelWidth) * factor
    let drawnHeight = Double(pixelHeight) * factor
    let left = viewLeft + (viewWidth - drawnWidth) / 2
    let top = viewTop + (viewHeight - drawnHeight) / 2
    guard x.isFinite, y.isFinite else { return nil }
    if !clampToContent,
      x < left || x >= left + drawnWidth || y < top || y >= top + drawnHeight
    {
      return nil
    }
    let boundedX = min(left + drawnWidth.nextDown, max(left, x))
    let boundedY = min(top + drawnHeight.nextDown, max(top, y))
    let pixelX = min(Double(pixelWidth - 1), max(0, (boundedX - left) / factor))
    let pixelY = min(Double(pixelHeight - 1), max(0, (boundedY - top) / factor))
    return (UInt32(pixelX), UInt32(pixelY))
  }

  public func globalPoint(pixelX: UInt32, pixelY: UInt32) throws -> (Double, Double) {
    guard pixelX < pixelWidth, pixelY < pixelHeight else { throw RemoteError.invalidRecord }
    return (originX + Double(pixelX) / Double(scale), originY + Double(pixelY) / Double(scale))
  }
}

/// Derives relative mouse movement from the absolute positions that Main sends.
///
/// macOS reveals a hidden Dock when the mouse keeps moving outward at the screen edge. The position
/// no longer changes there, so a move that stays at an edge counts as a push against it.
public struct PointerDeltaTracker: Equatable {
  /// The movement reported for one push, in points.
  public static let edgePush = 10.0
  /// How close to the edge counts as touching it. Covers rounding when the video is scaled.
  static let edgeTolerance = 2.0
  /// Movement along the edge above this is a slide, not a push.
  static let slideTolerance = 4.0

  private var last: CGPoint?

  public init() {}

  public mutating func reset() { last = nil }

  public mutating func move(to point: CGPoint, in bounds: CGRect) -> (x: Int64, y: Int64) {
    defer { last = point }
    guard let last else { return (0, 0) }
    var deltaX = Double(point.x - last.x)
    var deltaY = Double(point.y - last.y)
    let isPushX = deltaX == 0 && abs(deltaY) <= Self.slideTolerance
    let isPushY = deltaY == 0 && abs(deltaX) <= Self.slideTolerance
    if isPushX {
      deltaX = Self.push(Double(point.x), from: Double(bounds.minX), to: Double(bounds.maxX))
    }
    if isPushY {
      deltaY = Self.push(Double(point.y), from: Double(bounds.minY), to: Double(bounds.maxY))
    }
    return (Self.wholePoints(deltaX), Self.wholePoints(deltaY))
  }

  private static func push(_ value: Double, from lower: Double, to upper: Double) -> Double {
    if value >= upper - edgeTolerance { return edgePush }
    if value < lower + edgeTolerance { return -edgePush }
    return 0
  }

  /// Rounds away from zero so that a slow move is still reported as movement.
  private static func wholePoints(_ value: Double) -> Int64 {
    Int64(value.rounded(.awayFromZero))
  }
}

/// Tracks pressed keys and buttons so a disconnect can release every held input.
public struct PressedInputState: Equatable {
  public private(set) var keys: Set<UInt16> = []
  public private(set) var modifiers: Set<UInt16> = []
  public private(set) var buttons: Set<UInt8> = []
  public private(set) var modifierFlags: UInt64 = 0
  private var pointerX: UInt32 = 0
  private var pointerY: UInt32 = 0

  public init() {}

  public mutating func apply(_ event: InputEvent) {
    switch event {
    case .key(_, let code, let down, let flags, _):
      if down { keys.insert(code) } else { keys.remove(code) }
      modifierFlags = flags
    case .flagsChanged(_, let code, let down, let flags):
      if code != 57 {
        if down { modifiers.insert(code) } else { modifiers.remove(code) }
      }
      modifierFlags = flags
    case .pointer(_, let kind, let x, let y, let button, _):
      pointerX = x
      pointerY = y
      switch kind {
      case .leftDown, .rightDown, .otherDown: buttons.insert(button)
      case .leftUp, .rightUp, .otherUp: buttons.remove(button)
      case .move, .leftDrag, .rightDrag, .otherDrag: break
      }
    case .text:
      break
    case .allKeysUp:
      keys.removeAll()
      modifiers.removeAll()
      buttons.removeAll()
      modifierFlags = 0
    case .scroll: break
    }
  }

  public mutating func releaseAll(timestamp: UInt64) -> [InputEvent] {
    var events = keys.sorted().map {
      InputEvent.key(timestamp: timestamp, code: $0, isDown: false, flags: 0, isRepeat: false)
    }
    events += modifiers.sorted().map {
      InputEvent.flagsChanged(timestamp: timestamp, code: $0, isDown: false, flags: 0)
    }
    events += buttons.sorted().map {
      InputEvent.pointer(
        timestamp: timestamp, kind: $0 == 0 ? .leftUp : ($0 == 1 ? .rightUp : .otherUp),
        x: pointerX, y: pointerY, button: $0,
        clickCount: 0)
    }
    keys.removeAll()
    modifiers.removeAll()
    buttons.removeAll()
    modifierFlags = 0
    return events
  }
}

/// Coalesces queued mouse moves while preserving the order of key and button events.
public struct InputEventQueue: Equatable {
  public private(set) var events: [InputEvent] = []
  public init() {}

  public mutating func append(_ event: InputEvent) {
    if case .pointer(_, .move, _, _, _, _) = event,
      let last = events.last,
      case .pointer(_, .move, _, _, _, _) = last
    {
      events[events.count - 1] = event
      return
    }
    events.append(event)
  }

  public mutating func popFirst() -> InputEvent? {
    guard !events.isEmpty else { return nil }
    return events.removeFirst()
  }
}

/// Preserves fractional precise-scroll deltas until they accumulate to whole units.
public struct ScrollDeltaAccumulator: Equatable {
  public private(set) var remainder = 0.0

  public init() {}

  public mutating func quantize(_ value: Double, isPrecise: Bool) -> Int32? {
    guard value.isFinite else { return nil }
    let accumulated = value + (isPrecise ? remainder : 0)
    let bounded = min(Double(Int32.max), max(Double(Int32.min), accumulated))
    let whole = bounded.rounded(.towardZero)
    remainder = isPrecise && bounded == accumulated ? accumulated - whole : 0
    return Int32(whole)
  }
}

private func read16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
  UInt16(bytes[offset]) << 8 | UInt16(bytes[offset + 1])
}

private func read32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
  bytes[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
}

private func read64(_ bytes: [UInt8], _ offset: Int) -> UInt64 {
  bytes[offset..<offset + 8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
}
