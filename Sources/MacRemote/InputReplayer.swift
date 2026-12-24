import AppKit
import CoreGraphics
import MacRemoteCore
import Synchronization

protocol CGEventPosting {
  func post(_ event: CGEvent)
}

struct SystemCGEventPoster: CGEventPosting {
  func post(_ event: CGEvent) { event.post(tap: .cghidEventTap) }
}

final class InputReplayer {
  private let poster: CGEventPosting
  /// Guards the state below. Methods ending in `Locked` expect it held; nothing re-enters it.
  private let lock = Mutex(())
  private var pressed = PressedInputState()
  private var pointerDelta = PointerDeltaTracker()
  private var displayID: CGDirectDisplayID = CGMainDisplayID()
  private var pixelWidth: UInt32 = 1
  private var pixelHeight: UInt32 = 1
  private var isActive = false
  private let isOwnAppFrontmost: () -> Bool
  /// Set while a dropped ⌘Q is held down, so its key-up is dropped as well.
  private var suppressingQuitKey = false

  /// The virtual key code of Q.
  static let quitKeyCode: UInt16 = 12
  static let commandFlag: UInt64 = 0x0010_0000

  init(
    poster: CGEventPosting = SystemCGEventPoster(),
    isOwnAppFrontmost: @escaping () -> Bool = {
      NSWorkspace.shared.frontmostApplication?.processIdentifier
        == ProcessInfo.processInfo.processIdentifier
    }
  ) {
    self.poster = poster
    self.isOwnAppFrontmost = isOwnAppFrontmost
  }

  func configure(displayID: CGDirectDisplayID, pixelWidth: UInt32, pixelHeight: UInt32) {
    lock.withLock { _ in
      self.displayID = displayID
      self.pixelWidth = max(1, pixelWidth)
      self.pixelHeight = max(1, pixelHeight)
      pointerDelta.reset()
      isActive = true
    }
  }

  func suspend(timestamp: UInt64) {
    lock.withLock { _ in
      releaseAllLocked(timestamp: timestamp)
      isActive = false
    }
  }

  func replay(_ input: InputEvent) throws {
    try lock.withLock { _ in try replayLocked(input) }
  }

  private func replayLocked(_ input: InputEvent) throws {
    guard isActive else { return }
    if case .allKeysUp = input {
      releaseAllLocked(timestamp: input.timestamp)
      return
    }
    if case .pointer(_, _, let x, let y, _, _) = input {
      guard x < pixelWidth, y < pixelHeight else { throw RemoteError.invalidRecord }
    }
    if case .text(_, let text) = input {
      for event in Self.textEvents(text) { poster.post(event) }
      return
    }
    if shouldDropLocked(input) { return }
    guard let event = makeEvent(input) else { return }
    poster.post(event)
    pressed.apply(input)
  }

  /// A remote ⌘Q would quit this app, and with it the session, when this app is in front.
  /// Other apps still receive it.
  private func shouldDropLocked(_ input: InputEvent) -> Bool {
    guard case .key(_, let code, let isDown, let flags, _) = input, code == Self.quitKeyCode
    else { return false }
    if !isDown {
      defer { suppressingQuitKey = false }
      return suppressingQuitKey
    }
    if suppressingQuitKey { return true }
    guard flags & Self.commandFlag != 0, isOwnAppFrontmost() else { return false }
    suppressingQuitKey = true
    return true
  }

  func releaseAll(timestamp: UInt64) {
    lock.withLock { _ in releaseAllLocked(timestamp: timestamp) }
  }

  private func releaseAllLocked(timestamp: UInt64) {
    suppressingQuitKey = false
    for event in pressed.releaseAll(timestamp: timestamp) {
      if let cgEvent = makeEvent(event) { poster.post(cgEvent) }
    }
  }

  /// Key-down and key-up pairs carrying the text, at most 16 UTF-16 units each.
  static func textEvents(_ text: String) -> [CGEvent] {
    let units = Array(text.utf16)
    var events: [CGEvent] = []
    var start = 0
    while start < units.count {
      var end = min(units.count, start + 16)
      // Keep surrogate pairs together.
      if end < units.count, UTF16.isLeadSurrogate(units[end - 1]) { end -= 1 }
      let chunk = Array(units[start..<end])
      for isDown in [true, false] {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: isDown)
        else { continue }
        event.flags = []
        chunk.withUnsafeBufferPointer { buffer in
          event.keyboardSetUnicodeString(stringLength: buffer.count, unicodeString: buffer.baseAddress)
        }
        events.append(event)
      }
      start = end
    }
    return events
  }

  private func makeEvent(_ input: InputEvent) -> CGEvent? {
    switch input {
    case .key(_, let code, let isDown, let flags, let isRepeat):
      guard
        let event = CGEvent(
          keyboardEventSource: nil, virtualKey: code,
          keyDown: isDown)
      else { return nil }
      event.setIntegerValueField(.keyboardEventAutorepeat, value: isRepeat ? 1 : 0)
      event.flags = CGEventFlags(rawValue: flags & InputEvent.allowedModifierFlags)
      return event
    case .flagsChanged(_, let code, let isDown, let flags):
      guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: isDown) else {
        return nil
      }
      event.type = .flagsChanged
      event.flags = CGEventFlags(rawValue: flags & InputEvent.allowedModifierFlags)
      return event
    case .pointer(_, let kind, let x, let y, let button, let clicks):
      let bounds = CGDisplayBounds(displayID)
      let point = CGPoint(
        x: bounds.minX + CGFloat(x) * bounds.width / CGFloat(pixelWidth),
        y: bounds.minY + CGFloat(y) * bounds.height / CGFloat(pixelHeight))
      let type: CGEventType
      switch kind {
      case .move: type = .mouseMoved
      case .leftDown: type = .leftMouseDown
      case .leftUp: type = .leftMouseUp
      case .rightDown: type = .rightMouseDown
      case .rightUp: type = .rightMouseUp
      case .otherDown: type = .otherMouseDown
      case .otherUp: type = .otherMouseUp
      case .leftDrag: type = .leftMouseDragged
      case .rightDrag: type = .rightMouseDragged
      case .otherDrag: type = .otherMouseDragged
      }
      guard let buttonType = CGMouseButton(rawValue: UInt32(min(button, 2))),
        let event = CGEvent(
          mouseEventSource: nil, mouseType: type,
          mouseCursorPosition: point, mouseButton: buttonType)
      else { return nil }
      event.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
      event.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button))
      // Without a delta, macOS does not notice a push against the edge that reveals the Dock.
      switch kind {
      case .move, .leftDrag, .rightDrag, .otherDrag:
        let delta = pointerDelta.move(to: point, in: bounds)
        event.setIntegerValueField(.mouseEventDeltaX, value: delta.x)
        event.setIntegerValueField(.mouseEventDeltaY, value: delta.y)
      default: break
      }
      event.flags = CGEventFlags(rawValue: pressed.modifierFlags)
      return event
    case .scroll(_, let deltaX, let deltaY, let precise, let phase, let momentum):
      guard
        let event = CGEvent(
          scrollWheelEvent2Source: nil,
          units: precise ? .pixel : .line, wheelCount: 2,
          wheel1: Int32(deltaY), wheel2: Int32(deltaX), wheel3: 0)
      else { return nil }
      event.setIntegerValueField(.scrollWheelEventScrollPhase, value: Int64(phase))
      event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum))
      event.setIntegerValueField(.scrollWheelEventIsContinuous, value: precise ? 1 : 0)
      event.flags = CGEventFlags(rawValue: pressed.modifierFlags)
      return event
    case .allKeysUp, .text: return nil
    }
  }
}

func inputPostingPermissionGranted(
  accessibilityTrusted: Bool,
  postEventAccessGranted: Bool
) -> Bool {
  accessibilityTrusted || postEventAccessGranted
}

func canPostInputEvents(
  accessibilityTrustCheck: () -> Bool = { AXIsProcessTrusted() },
  postEventAccessCheck: () -> Bool = { CGPreflightPostEventAccess() }
) -> Bool {
  inputPostingPermissionGranted(
    accessibilityTrusted: accessibilityTrustCheck(),
    postEventAccessGranted: postEventAccessCheck())
}
