import AppKit
import IOSurface
import MacRemoteCore
import Synchronization
import SwiftUI

struct RemoteDisplaySurface: NSViewRepresentable {
  let presenter: RemoteSurfacePresenter
  let stream: StreamStart?
  let onInput: (InputEvent) -> Void

  func makeNSView(context: Context) -> SurfaceView {
    let view = SurfaceView()
    view.onInput = onInput
    view.stream = stream
    presenter.attach(view)
    return view
  }

  func updateNSView(_ nsView: SurfaceView, context: Context) {
    nsView.onInput = onInput
    nsView.stream = stream
    presenter.attach(nsView)
  }
}

struct CornerHoverTracker: NSViewRepresentable {
  @Binding var isHovering: Bool

  func makeNSView(context: Context) -> CornerHoverTrackingView {
    let view = CornerHoverTrackingView()
    view.onHover = { isHovering = $0 }
    return view
  }

  func updateNSView(_ nsView: CornerHoverTrackingView, context: Context) {
    nsView.onHover = { isHovering = $0 }
  }
}

final class CornerHoverTrackingView: NSView {
  var onHover: ((Bool) -> Void)?

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    trackingAreas.forEach(removeTrackingArea)
    addTrackingArea(
      NSTrackingArea(
        rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
        owner: self, userInfo: nil))
  }

  override func mouseEntered(with event: NSEvent) { onHover?(true) }
  override func mouseExited(with event: NSEvent) { onHover?(false) }

  override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class RemoteSurfacePresenter {
  private weak var view: SurfaceView?
  private var lastSurface: IOSurface?
  private var lastPixelBuffer: CVPixelBuffer?
  /// Read on decode threads, changed on the main thread.
  private let generation = Mutex(SurfaceGeneration())

  func attach(_ view: SurfaceView) {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self, weak view] in
        guard let self, let view else { return }
        self.attach(view)
      }
      return
    }
    self.view = view
    view.onWindowAttached = { [weak self, weak view] in
      guard let self, let view else { return }
      self.restoreLastSurface(in: view)
    }
    restoreLastSurface(in: view)
  }

  func display(_ surface: IOSurface, retaining pixelBuffer: CVPixelBuffer? = nil,
               onApplied: @escaping () -> Void) {
    let displayGeneration = generation.withLock { $0.value }
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      let isCurrent = self.generation.withLock { $0.accepts(displayGeneration) }
      guard isCurrent else { return }
      self.lastSurface = surface
      self.lastPixelBuffer = pixelBuffer
      guard let view = self.view, view.window != nil else {
        onApplied()
        return
      }
      view.display(surface, onApplied: onApplied)
    }
  }

  func clear() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.clear() }
      return
    }
    generation.withLock { $0.invalidate() }
    lastSurface = nil
    lastPixelBuffer = nil
    view?.display(nil, onApplied: {})
  }

  private func restoreLastSurface(in view: SurfaceView) {
    guard view.window != nil, let lastSurface else { return }
    view.display(lastSurface, onApplied: {})
  }
}

final class SurfaceView: NSView {
  private var surface: IOSurface?
  var onInput: ((InputEvent) -> Void)?
  var onWindowAttached: (() -> Void)?
  var stream: StreamStart?
  private var resignObserver: NSObjectProtocol?
  private var applicationObservers: [NSObjectProtocol] = []
  private var dragMonitorTokens: [Any] = []
  private var activeDrag: (kind: InputEvent.PointerKind, button: UInt8)?
  private var forwardedKeyCodes: Set<UInt16> = []
  private var inputModeKeySynthesis = InputModeKeySynthesisState()
  private var pressedModifierCodes: Set<UInt16> = []
  private var modifierFlags: UInt64 = 0
  private var capsLockOn = false
  private var localControlCommandShortcut = false
  private var scrollAccumulatorX = ScrollDeltaAccumulator()
  private var scrollAccumulatorY = ScrollDeltaAccumulator()

  override var acceptsFirstResponder: Bool { true }
  override var inputContext: NSTextInputContext? { nil }

  override func resignFirstResponder() -> Bool {
    resetInputTracking()
    return super.resignFirstResponder()
  }

  override func viewWillMove(toWindow newWindow: NSWindow?) {
    if newWindow == nil { resetInputTracking() }
    super.viewWillMove(toWindow: newWindow)
  }

  override func viewDidMoveToWindow() {
    super.viewDidMoveToWindow()
    if window != nil { onWindowAttached?() }
    window?.acceptsMouseMovedEvents = true
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    for observer in applicationObservers { NotificationCenter.default.removeObserver(observer) }
    applicationObservers.removeAll()
    resignObserver = window.map { window in
      NotificationCenter.default.addObserver(
        forName: NSWindow.didResignKeyNotification, object: window, queue: .main
      ) { [weak self] _ in
        self?.resetInputTracking()
      }
    }
    applicationObservers = [
      NSApplication.didResignActiveNotification, NSMenu.didBeginTrackingNotification,
    ].map { name in
      NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
        [weak self] _ in self?.resetInputTracking()
      }
    }
    if window?.isKeyWindow == true { window?.makeFirstResponder(self) }
  }

  deinit {
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
    for observer in applicationObservers { NotificationCenter.default.removeObserver(observer) }
    removeDragMonitors()
  }

  override func mouseDown(with event: NSEvent) {
    beginMouseButton(event, kind: .leftDown, button: 0)
  }

  override func mouseUp(with event: NSEvent) { pointer(event, kind: .leftUp, button: 0) }
  override func rightMouseDown(with event: NSEvent) {
    beginMouseButton(event, kind: .rightDown, button: 1)
  }
  override func rightMouseUp(with event: NSEvent) { pointer(event, kind: .rightUp, button: 1) }

  override func otherMouseDown(with event: NSEvent) {
    guard let button = otherButtonNumber(event) else { return }
    beginMouseButton(event, kind: .otherDown, button: button)
  }

  override func otherMouseUp(with event: NSEvent) {
    guard let button = otherButtonNumber(event) else { return }
    pointer(event, kind: .otherUp, button: button)
  }

  override func mouseMoved(with event: NSEvent) {
    // In full screen the black bars extend the screen edge, so a fast move into them still reaches
    // the edge of the remote screen and its Dock.
    let isFullScreen = window?.styleMask.contains(.fullScreen) == true
    pointer(event, kind: .move, button: 0, clampToContent: isFullScreen)
  }
  override func mouseDragged(with event: NSEvent) {
    pointer(event, kind: .leftDrag, button: 0, clampToContent: true)
  }
  override func rightMouseDragged(with event: NSEvent) {
    pointer(event, kind: .rightDrag, button: 1, clampToContent: true)
  }
  override func otherMouseDragged(with event: NSEvent) {
    guard let button = otherButtonNumber(event) else { return }
    pointer(event, kind: .otherDrag, button: button, clampToContent: true)
  }

  override func keyDown(with event: NSEvent) {
    sendKey(event, isDown: true)
  }

  override func keyUp(with event: NSEvent) { sendKey(event, isDown: false) }

  override func flagsChanged(with event: NSEvent) {
    guard isReadyForInput else { return }
    let code = UInt16(event.keyCode)
    modifierFlags = event.cgEvent?.flags.rawValue ?? 0
    modifierFlags &= InputEvent.allowedModifierFlags
    if code == 57 {
      let isOn = event.modifierFlags.contains(.capsLock)
      guard isOn != capsLockOn else { return }
      capsLockOn = isOn
      sendModifier(code: code, isDown: isOn)
      return
    }
    guard (54...63).contains(code) else { return }
    let isDown = !pressedModifierCodes.contains(code)
    if isDown { pressedModifierCodes.insert(code) } else { pressedModifierCodes.remove(code) }
    if hasLocalControlCommandShortcut {
      if !localControlCommandShortcut {
        localControlCommandShortcut = true
        sendAllKeysUp()
      }
      return
    }
    if localControlCommandShortcut {
      localControlCommandShortcut = false
      return
    }
    if !isDown && (code == 54 || code == 55) { releaseForwardedKeys() }
    sendModifier(code: code, isDown: isDown)
  }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    guard event.type == .keyDown, isReadyForInput else {
      return super.performKeyEquivalent(with: event)
    }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if flags.contains([.control, .command]) { return super.performKeyEquivalent(with: event) }
    sendKey(event, isDown: true)
    return true
  }

  override func scrollWheel(with event: NSEvent) {
    guard window?.isKeyWindow == true, window?.firstResponder === self else { return }
    guard event.scrollingDeltaX.isFinite, event.scrollingDeltaY.isFinite else { return }
    let deltaX = quantizeScroll(
      Double(event.scrollingDeltaX), isPrecise: event.hasPreciseScrollingDeltas,
      accumulator: &scrollAccumulatorX)
    let deltaY = quantizeScroll(
      Double(event.scrollingDeltaY), isPrecise: event.hasPreciseScrollingDeltas,
      accumulator: &scrollAccumulatorY)
    let phase = scrollPhase(event.phase)
    let momentum = momentumPhase(event.momentumPhase)
    guard deltaX != 0 || deltaY != 0 || phase != 0 || momentum != 0 else { return }
    onInput?(
      .scroll(
        timestamp: DispatchTime.now().uptimeNanoseconds,
        deltaX: deltaX, deltaY: deltaY, isPrecise: event.hasPreciseScrollingDeltas,
        phase: phase, momentumPhase: momentum))
  }

  private func sendKey(_ event: NSEvent, isDown: Bool) {
    guard isReadyForInput, event.keyCode <= 0xff else { return }
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if !MainInputShortcut.shouldForwardKey(
      keyCode: event.keyCode, isDown: isDown,
      controlDown: flags.contains(.control), commandDown: flags.contains(.command))
    {
      if isDown {
        localControlCommandShortcut = true
        sendAllKeysUp()
      }
      return
    }
    if localControlCommandShortcut { return }
    if isDown, flags.contains([.control, .command]) {
      localControlCommandShortcut = true
      sendAllKeysUp()
      return
    }
    let code = UInt16(event.keyCode)
    if isDown { inputModeKeySynthesis.keyDown(code) }
    let eventFlags =
      (event.cgEvent?.flags.rawValue ?? modifierFlags)
      & InputEvent.allowedModifierFlags
    // The input method on Main consumes the key-down of Eisu and Kana, including when IME
    // switching tools post them. Only the key-up reaches this view, so send a full press to switch
    // the input mode on Secondary as well.
    let synthesizeInputModePress = !isDown
      && inputModeKeySynthesis.shouldSynthesizePressOnKeyUp(
        code: code, wasForwardedDown: forwardedKeyCodes.contains(code))
    if synthesizeInputModePress {
      onInput?(
        .key(
          timestamp: DispatchTime.now().uptimeNanoseconds,
          code: code, isDown: true, flags: eventFlags, isRepeat: false))
    }
    if isDown { forwardedKeyCodes.insert(code) } else { forwardedKeyCodes.remove(code) }
    onInput?(
      .key(
        timestamp: DispatchTime.now().uptimeNanoseconds,
        code: code, isDown: isDown, flags: eventFlags, isRepeat: event.isARepeat))
  }

  private func sendModifier(code: UInt16, isDown: Bool) {
    onInput?(
      .flagsChanged(
        timestamp: DispatchTime.now().uptimeNanoseconds,
        code: code, isDown: isDown, flags: modifierFlags))
  }

  private func releaseForwardedKeys() {
    for code in forwardedKeyCodes.sorted() where !(54...63).contains(code) {
      inputModeKeySynthesis.markReleasedBeforeKeyUp(code)
      onInput?(
        .key(
          timestamp: DispatchTime.now().uptimeNanoseconds,
          code: code, isDown: false, flags: modifierFlags, isRepeat: false))
    }
    forwardedKeyCodes.removeAll()
  }

  private var hasLocalControlCommandShortcut: Bool {
    let hasControl = pressedModifierCodes.contains(59) || pressedModifierCodes.contains(62)
    let hasCommand = pressedModifierCodes.contains(54) || pressedModifierCodes.contains(55)
    return hasControl && hasCommand
  }

  private var isReadyForInput: Bool {
    window?.isKeyWindow == true && window?.firstResponder === self
  }

  private func sendAllKeysUp() {
    for code in forwardedKeyCodes { inputModeKeySynthesis.markReleasedBeforeKeyUp(code) }
    onInput?(.allKeysUp(timestamp: DispatchTime.now().uptimeNanoseconds))
    forwardedKeyCodes.removeAll()
  }

  private func resetInputTracking() {
    sendAllKeysUp()
    pressedModifierCodes.removeAll()
    modifierFlags = 0
    capsLockOn = false
    localControlCommandShortcut = false
    activeDrag = nil
  }

  private func beginMouseButton(
    _ event: NSEvent, kind: InputEvent.PointerKind, button: UInt8
  ) {
    window?.makeFirstResponder(self)
    pointer(event, kind: kind, button: button)
    activeDrag = (kind, button)
    installDragMonitors()
  }

  private func otherButtonNumber(_ event: NSEvent) -> UInt8? {
    guard (2...31).contains(event.buttonNumber) else { return nil }
    return UInt8(event.buttonNumber)
  }

  private func installDragMonitors() {
    removeDragMonitors()
    let mask: NSEvent.EventTypeMask = [
      .leftMouseDragged, .leftMouseUp, .rightMouseDragged, .rightMouseUp,
      .otherMouseDragged, .otherMouseUp,
    ]
    if let local = NSEvent.addLocalMonitorForEvents(
      matching: mask,
      handler: { [weak self] event in
        guard let self, self.activeDrag != nil else { return event }
        return self.trackDragEvent(event) ? nil : event
      })
    {
      dragMonitorTokens.append(local)
    }
    if let global = NSEvent.addGlobalMonitorForEvents(
      matching: mask,
      handler: { [weak self] event in
        _ = self?.trackDragEvent(event)
      })
    {
      dragMonitorTokens.append(global)
    }
  }

  @discardableResult
  private func trackDragEvent(_ event: NSEvent) -> Bool {
    guard let activeDrag else { return false }
    let kind: InputEvent.PointerKind
    let button: UInt8
    switch event.type {
    case .leftMouseDragged where activeDrag.button == 0:
      kind = .leftDrag
      button = 0
    case .rightMouseDragged where activeDrag.button == 1:
      kind = .rightDrag
      button = 1
    case .otherMouseDragged where activeDrag.button >= 2:
      kind = .otherDrag
      button = activeDrag.button
    case .leftMouseUp where activeDrag.button == 0:
      kind = .leftUp
      button = 0
    case .rightMouseUp where activeDrag.button == 1:
      kind = .rightUp
      button = 1
    case .otherMouseUp where activeDrag.button >= 2:
      kind = .otherUp
      button = activeDrag.button
    default:
      return false
    }
    pointer(event, kind: kind, button: button, clampToContent: true, tracked: true)
    if kind == .leftUp || kind == .rightUp || kind == .otherUp {
      self.activeDrag = nil
      removeDragMonitors()
    }
    return true
  }

  private func removeDragMonitors() {
    for token in dragMonitorTokens { NSEvent.removeMonitor(token) }
    dragMonitorTokens.removeAll()
  }

  private func pointer(
    _ event: NSEvent, kind: InputEvent.PointerKind, button: UInt8,
    clampToContent: Bool = false, tracked: Bool = false
  ) {
    guard tracked || isReadyForInput, let stream, let onInput else { return }
    let point: NSPoint
    if tracked, let targetWindow = window {
      if let sourceWindow = event.window {
        let screenPoint = sourceWindow.convertPoint(toScreen: event.locationInWindow)
        point = convert(targetWindow.convertPoint(fromScreen: screenPoint), from: nil)
      } else {
        point = convert(targetWindow.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
      }
    } else {
      point = convert(event.locationInWindow, from: nil)
    }
    guard
      let mapper = try? InputCoordinateMapper(
        pixelWidth: stream.width, pixelHeight: stream.height, scale: 1,
        originX: 0, originY: 0),
      let pixel = mapper.pixelPoint(
        x: Double(point.x), y: Double(bounds.maxY - point.y),
        view: CGRect(origin: .zero, size: bounds.size), clampToContent: clampToContent)
    else { return }
    onInput(
      .pointer(
        timestamp: DispatchTime.now().uptimeNanoseconds, kind: kind,
        x: pixel.0, y: pixel.1, button: button,
        clickCount: UInt8(clamping: min(event.clickCount, 31))))
  }

  private func quantizeScroll(
    _ value: Double, isPrecise: Bool, accumulator: inout ScrollDeltaAccumulator
  ) -> Int32 {
    accumulator.quantize(value, isPrecise: isPrecise) ?? 0
  }

  private func scrollPhase(_ phase: NSEvent.Phase) -> UInt8 {
    var result: UInt8 = 0
    if phase.contains(.began) { result |= 1 }
    if phase.contains(.changed) { result |= 2 }
    if phase.contains(.ended) { result |= 4 }
    if phase.contains(.cancelled) { result |= 8 }
    if phase.contains(.mayBegin) { result |= 128 }
    if phase.contains(.stationary) { result |= 2 }
    return result
  }

  private func momentumPhase(_ phase: NSEvent.Phase) -> UInt8 {
    if phase.contains(.ended) || phase.contains(.cancelled) { return 3 }
    if phase.contains(.began) || phase.contains(.mayBegin) { return 1 }
    if phase.contains(.changed) || phase.contains(.stationary) { return 2 }
    return 0
  }

  func display(_ surface: IOSurface?, onApplied: @escaping () -> Void) {
    dispatchPrecondition(condition: .onQueue(.main))
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    self.surface = surface
    layer?.contents = surface.map { $0 as AnyObject }
    CATransaction.commit()
    CATransaction.flush()
    onApplied()
  }

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    wantsLayer = true
    configureLayer()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    wantsLayer = true
    configureLayer()
  }

  override func makeBackingLayer() -> CALayer {
    let layer = CALayer()
    layer.contentsGravity = .resizeAspect
    return layer
  }

  private func configureLayer() {
    layer?.contentsGravity = .resizeAspect
  }
}
