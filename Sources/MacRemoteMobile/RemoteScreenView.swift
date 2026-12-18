import AVFoundation
import MacRemoteCore
import UIKit

/// Shows the Secondary screen and turns touches, a pointer and a hardware keyboard into input.
///
/// Touch works like a trackpad: one finger moves the cursor, a tap clicks, tap-then-drag drags,
/// two fingers scroll or right-click, and pinching zooms the local view. An iPad pointer
/// (trackpad or mouse) and keyboard act directly.
final class RemoteScreenView: UIView, UIGestureRecognizerDelegate, UIPointerInteractionDelegate {
  var onInput: ((InputEvent) -> Void)?
  /// Modifier flags latched on the on-screen key bar, added to every key and click.
  var latchedFlags: () -> UInt64 = { 0 }
  /// Called after a click or key so the on-screen key bar can release latched modifiers.
  var onActionFinished: () -> Void = {}
  var inputEnabled = true
  /// Reports the window size when it changes, for example when an iPad window is resized.
  var onWindowSizeChange: (CGSize) -> Void = { _ in }
  private var reportedWindowSize: CGSize?

  var stream: StreamStart? {
    didSet {
      guard stream?.width != oldValue?.width || stream?.height != oldValue?.height else { return }
      if let stream { cursor = CGPoint(x: CGFloat(stream.width) / 2, y: CGFloat(stream.height) / 2) }
      zoom = 1
      offset = .zero
      setNeedsLayout()
    }
  }

  let displayLayer = AVSampleBufferDisplayLayer()
  private let contentView = UIView()
  private let cursorView = UIImageView(image: RemoteScreenView.cursorImage)

  /// Cursor position in remote pixels.
  private var cursor = CGPoint.zero
  private var zoom: CGFloat = 1
  private var offset = CGPoint.zero

  private var lastTap: (time: TimeInterval, count: Int, cursor: CGPoint)?
  private var dragging = false
  private enum TwoFingerMode { case undecided, scroll, zoom }
  private var twoFingerMode = TwoFingerMode.undecided
  private var pinchStartZoom: CGFloat = 1
  private var lastPinchLocation: CGPoint?
  private var scrollRemainder = CGPoint.zero
  private var momentumLink: CADisplayLink?
  private var momentumVelocity = CGPoint.zero
  private var momentumStarted = false
  private var pointerDown: InputEvent.PointerKind?
  private var hardwareFlags: UInt64 = 0
  private var capsLockOn = false
  private var heldKeys: Set<UInt16> = []
  private var repeatTimer: Timer?

  private lazy var onePan = UIPanGestureRecognizer(target: self, action: #selector(handleOnePan))
  private lazy var twoPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoPan))
  private lazy var tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
  private lazy var twoTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoTap))
  private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))
  private lazy var hover = UIHoverGestureRecognizer(target: self, action: #selector(handleHover))
  private lazy var pointerScroll = UIPanGestureRecognizer(
    target: self, action: #selector(handlePointerScroll))

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .black
    clipsToBounds = true
    isMultipleTouchEnabled = true
    displayLayer.videoGravity = .resize
    contentView.layer.addSublayer(displayLayer)
    contentView.isUserInteractionEnabled = false
    addSubview(contentView)
    cursorView.layer.anchorPoint = .zero
    cursorView.isUserInteractionEnabled = false
    addSubview(cursorView)

    let direct = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
    onePan.maximumNumberOfTouches = 1
    twoPan.minimumNumberOfTouches = 2
    twoPan.maximumNumberOfTouches = 2
    twoTap.numberOfTouchesRequired = 2
    for recognizer in [onePan, twoPan, tap, twoTap, pinch] as [UIGestureRecognizer] {
      recognizer.allowedTouchTypes = direct
      recognizer.delegate = self
      addGestureRecognizer(recognizer)
    }
    pointerScroll.allowedScrollTypesMask = .all
    pointerScroll.allowedTouchTypes = []
    pointerScroll.maximumNumberOfTouches = 0
    addGestureRecognizer(pointerScroll)
    addGestureRecognizer(hover)
    addInteraction(UIPointerInteraction(delegate: self))
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

  // MARK: - Layout

  private var fitRect: CGRect {
    guard let stream, stream.width > 0, stream.height > 0 else { return bounds }
    return AVMakeRect(
      aspectRatio: CGSize(width: CGFloat(stream.width), height: CGFloat(stream.height)),
      insideRect: bounds)
  }

  /// View points per remote pixel at zoom 1.
  private var pointsPerPixel: CGFloat {
    guard let stream, stream.width > 0 else { return 1 }
    return fitRect.width / CGFloat(stream.width)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    // The window, not this view, sets the size: the key bar must not reshape the Mac's display.
    if let size = window?.bounds.size, size != reportedWindowSize {
      if reportedWindowSize != nil { onWindowSizeChange(size) }
      reportedWindowSize = size
    }
    let fit = fitRect
    clampOffset()
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    contentView.transform = .identity
    contentView.bounds = CGRect(origin: .zero, size: fit.size)
    contentView.center = CGPoint(x: fit.midX + offset.x, y: fit.midY + offset.y)
    contentView.transform = CGAffineTransform(scaleX: zoom, y: zoom)
    displayLayer.frame = contentView.bounds
    CATransaction.commit()
    updateCursorView()
  }

  private func clampOffset() {
    let fit = fitRect
    let maxX = max(0, (fit.width * zoom - fit.width) / 2)
    let maxY = max(0, (fit.height * zoom - fit.height) / 2)
    offset.x = min(maxX, max(-maxX, offset.x))
    offset.y = min(maxY, max(-maxY, offset.y))
  }

  private func viewPoint(forPixel pixel: CGPoint) -> CGPoint {
    let fit = fitRect
    let scale = pointsPerPixel * zoom
    return CGPoint(
      x: fit.midX + offset.x + (pixel.x - fit.width / pointsPerPixel / 2) * scale,
      y: fit.midY + offset.y + (pixel.y - fit.height / pointsPerPixel / 2) * scale)
  }

  private func pixel(forViewPoint point: CGPoint) -> CGPoint {
    let fit = fitRect
    let scale = pointsPerPixel * zoom
    return clamped(CGPoint(
      x: (point.x - fit.midX - offset.x) / scale + fit.width / pointsPerPixel / 2,
      y: (point.y - fit.midY - offset.y) / scale + fit.height / pointsPerPixel / 2))
  }

  private func clamped(_ point: CGPoint) -> CGPoint {
    guard let stream else { return .zero }
    return CGPoint(
      x: min(CGFloat(stream.width) - 1, max(0, point.x)),
      y: min(CGFloat(stream.height) - 1, max(0, point.y)))
  }

  private func updateCursorView() {
    cursorView.isHidden = stream == nil
    cursorView.frame.origin = viewPoint(forPixel: cursor)
  }

  /// Pans a zoomed view so the cursor stays inside it.
  private func followCursor() {
    guard zoom > 1 else { return }
    let point = viewPoint(forPixel: cursor)
    let inset = bounds.insetBy(dx: 40, dy: 40)
    if point.x < inset.minX { offset.x += inset.minX - point.x }
    if point.x > inset.maxX { offset.x -= point.x - inset.maxX }
    if point.y < inset.minY { offset.y += inset.minY - point.y }
    if point.y > inset.maxY { offset.y -= point.y - inset.maxY }
    setNeedsLayout()
  }

  func resetZoom() {
    zoom = 1
    offset = .zero
    setNeedsLayout()
  }

  // MARK: - Sending

  private var now: UInt64 { DispatchTime.now().uptimeNanoseconds }

  private func sendPointer(_ kind: InputEvent.PointerKind, clickCount: Int = 0) {
    guard inputEnabled, stream != nil else { return }
    let button: UInt8 = switch kind {
    case .rightDown, .rightUp, .rightDrag: 1
    case .otherDown, .otherUp, .otherDrag: 2
    default: 0
    }
    onInput?(.pointer(
      timestamp: now, kind: kind, x: UInt32(cursor.x), y: UInt32(cursor.y), button: button,
      clickCount: UInt8(clamping: min(clickCount, 31))))
  }

  private func moveCursor(to pixel: CGPoint) {
    cursor = clamped(pixel)
    followCursor()
    updateCursorView()
  }

  // MARK: - Touch: trackpad style

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
  ) -> Bool {
    let pair: Set<UIGestureRecognizer> = [gestureRecognizer, other]
    return pair == [twoPan, pinch]
  }

  @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
    guard recognizer.state == .ended else { return }
    stopMomentum()
    let time = ProcessInfo.processInfo.systemUptime
    var count = 1
    if let lastTap, time - lastTap.time < 0.35, lastTap.cursor == cursor {
      count = min(3, lastTap.count + 1)
    }
    lastTap = (time, count, cursor)
    sendPointer(.leftDown, clickCount: count)
    sendPointer(.leftUp, clickCount: count)
    onActionFinished()
  }

  @objc private func handleTwoTap(_ recognizer: UITapGestureRecognizer) {
    guard recognizer.state == .ended else { return }
    stopMomentum()
    sendPointer(.rightDown, clickCount: 1)
    sendPointer(.rightUp, clickCount: 1)
    onActionFinished()
  }

  @objc private func handleOnePan(_ recognizer: UIPanGestureRecognizer) {
    switch recognizer.state {
    case .began:
      stopMomentum()
      // A drag starts when the finger comes back down right after a tap.
      if let lastTap, ProcessInfo.processInfo.systemUptime - lastTap.time < 0.3 {
        dragging = true
        sendPointer(.leftDown, clickCount: 1)
      }
    case .changed:
      let translation = recognizer.translation(in: self)
      recognizer.setTranslation(.zero, in: self)
      let velocity = recognizer.velocity(in: self)
      let speed = hypot(velocity.x, velocity.y)
      let acceleration = 1 + min(1.5, speed / 1500)
      let scale = acceleration / (pointsPerPixel * zoom)
      moveCursor(to: CGPoint(
        x: cursor.x + translation.x * scale, y: cursor.y + translation.y * scale))
      sendPointer(dragging ? .leftDrag : .move, clickCount: dragging ? 1 : 0)
    case .ended, .cancelled, .failed:
      if dragging {
        dragging = false
        sendPointer(.leftUp, clickCount: 1)
        onActionFinished()
      }
      lastTap = nil
    default:
      break
    }
  }

  @objc private func handleTwoPan(_ recognizer: UIPanGestureRecognizer) {
    switch recognizer.state {
    case .began:
      stopMomentum()
      twoFingerMode = .undecided
      scrollRemainder = .zero
    case .changed:
      if twoFingerMode == .undecided {
        let total = recognizer.translation(in: self)
        if hypot(total.x, total.y) > 10 {
          twoFingerMode = .scroll
          recognizer.setTranslation(.zero, in: self)
          sendScroll(.zero, phase: 1, momentum: 0)
        }
        return
      }
      guard twoFingerMode == .scroll else { return }
      let translation = recognizer.translation(in: self)
      recognizer.setTranslation(.zero, in: self)
      sendScroll(translation, phase: 2, momentum: 0)
    case .ended, .cancelled, .failed:
      guard twoFingerMode == .scroll else { return }
      sendScroll(.zero, phase: 4, momentum: 0)
      if recognizer.state == .ended { startMomentum(recognizer.velocity(in: self)) }
    default:
      break
    }
  }

  @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
    switch recognizer.state {
    case .began:
      pinchStartZoom = zoom
      lastPinchLocation = recognizer.location(in: self)
    case .changed:
      if twoFingerMode == .undecided, abs(recognizer.scale - 1) > 0.08 {
        twoFingerMode = .zoom
      }
      guard twoFingerMode == .zoom, recognizer.numberOfTouches >= 2 else { return }
      let location = recognizer.location(in: self)
      let fit = fitRect
      let previousCenter = CGPoint(x: fit.midX + offset.x, y: fit.midY + offset.y)
      let anchor = lastPinchLocation ?? location
      let newZoom = min(5, max(1, pinchStartZoom * recognizer.scale))
      // Keep the content under the fingers in place while they move and spread.
      let contentPoint = CGPoint(
        x: (anchor.x - previousCenter.x) / zoom, y: (anchor.y - previousCenter.y) / zoom)
      let newCenter = CGPoint(
        x: location.x - contentPoint.x * newZoom, y: location.y - contentPoint.y * newZoom)
      zoom = newZoom
      offset = CGPoint(x: newCenter.x - fit.midX, y: newCenter.y - fit.midY)
      lastPinchLocation = location
      setNeedsLayout()
    default:
      lastPinchLocation = nil
    }
  }

  // MARK: - Scrolling

  private func sendScroll(_ delta: CGPoint, phase: UInt8, momentum: UInt8) {
    guard inputEnabled, stream != nil else { return }
    let x = delta.x * 1.5 + scrollRemainder.x
    let y = delta.y * 1.5 + scrollRemainder.y
    let deltaX = Int32(x.rounded(.towardZero))
    let deltaY = Int32(y.rounded(.towardZero))
    scrollRemainder = CGPoint(x: x - CGFloat(deltaX), y: y - CGFloat(deltaY))
    guard deltaX != 0 || deltaY != 0 || phase != 0 || momentum != 0 else { return }
    onInput?(.scroll(
      timestamp: now, deltaX: deltaX, deltaY: deltaY, isPrecise: true, phase: phase,
      momentumPhase: momentum))
  }

  private func startMomentum(_ velocity: CGPoint) {
    guard hypot(velocity.x, velocity.y) > 200 else { return }
    momentumVelocity = velocity
    momentumStarted = false
    let link = CADisplayLink(target: self, selector: #selector(stepMomentum))
    link.add(to: .main, forMode: .common)
    momentumLink = link
  }

  @objc private func stepMomentum(_ link: CADisplayLink) {
    let interval = max(1.0 / 120, link.targetTimestamp - link.timestamp)
    momentumVelocity.x *= 0.95
    momentumVelocity.y *= 0.95
    guard hypot(momentumVelocity.x, momentumVelocity.y) > 30 else {
      stopMomentum()
      return
    }
    let delta = CGPoint(x: momentumVelocity.x * interval, y: momentumVelocity.y * interval)
    sendScroll(delta, phase: 0, momentum: momentumStarted ? 2 : 1)
    momentumStarted = true
  }

  private func stopMomentum() {
    guard let momentumLink else { return }
    momentumLink.invalidate()
    self.momentumLink = nil
    if momentumStarted { sendScroll(.zero, phase: 0, momentum: 3) }
    momentumStarted = false
  }

  // MARK: - Pointer: iPad trackpad and mouse

  func pointerInteraction(
    _ interaction: UIPointerInteraction, styleFor region: UIPointerRegion
  ) -> UIPointerStyle? {
    stream == nil ? nil : .hidden()
  }

  @objc private func handleHover(_ recognizer: UIHoverGestureRecognizer) {
    guard recognizer.state == .began || recognizer.state == .changed, pointerDown == nil else {
      return
    }
    moveCursor(to: pixel(forViewPoint: recognizer.location(in: self)))
    sendPointer(.move)
  }

  @objc private func handlePointerScroll(_ recognizer: UIPanGestureRecognizer) {
    switch recognizer.state {
    case .began:
      stopMomentum()
      scrollRemainder = .zero
      sendScroll(.zero, phase: 1, momentum: 0)
    case .changed:
      let translation = recognizer.translation(in: self)
      recognizer.setTranslation(.zero, in: self)
      sendScroll(translation, phase: 2, momentum: 0)
    case .ended, .cancelled, .failed:
      sendScroll(.zero, phase: 4, momentum: 0)
      if recognizer.state == .ended { startMomentum(recognizer.velocity(in: self)) }
    default:
      break
    }
  }

  override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard let touch = touches.first(where: { $0.type == .indirectPointer }) else {
      super.touchesBegan(touches, with: event)
      return
    }
    becomeFirstResponder()
    stopMomentum()
    let secondary = event?.buttonMask.contains(.secondary) == true
    moveCursor(to: pixel(forViewPoint: touch.location(in: self)))
    let kind: InputEvent.PointerKind = secondary ? .rightDown : .leftDown
    pointerDown = kind
    sendPointer(kind, clickCount: max(1, touch.tapCount))
  }

  override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard let touch = touches.first(where: { $0.type == .indirectPointer }),
      let pointerDown
    else {
      super.touchesMoved(touches, with: event)
      return
    }
    moveCursor(to: pixel(forViewPoint: touch.location(in: self)))
    sendPointer(pointerDown == .rightDown ? .rightDrag : .leftDrag, clickCount: 1)
  }

  override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard let touch = touches.first(where: { $0.type == .indirectPointer }),
      let down = pointerDown
    else {
      super.touchesEnded(touches, with: event)
      return
    }
    pointerDown = nil
    moveCursor(to: pixel(forViewPoint: touch.location(in: self)))
    sendPointer(down == .rightDown ? .rightUp : .leftUp, clickCount: max(1, touch.tapCount))
    onActionFinished()
  }

  override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
    guard touches.contains(where: { $0.type == .indirectPointer }), let down = pointerDown else {
      super.touchesCancelled(touches, with: event)
      return
    }
    pointerDown = nil
    sendPointer(down == .rightDown ? .rightUp : .leftUp, clickCount: 1)
  }

  // MARK: - Hardware keyboard

  override var canBecomeFirstResponder: Bool { true }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil { becomeFirstResponder() } else { releaseKeys() }
  }

  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    var unhandled = Set<UIPress>()
    for press in presses {
      guard let key = press.key, let code = MacKeyCode.fromHIDUsage(key.keyCode.rawValue) else {
        unhandled.insert(press)
        continue
      }
      if code == MacKeyCode.capsLock {
        capsLockOn.toggle()
        hardwareFlags = capsLockOn
          ? hardwareFlags | MacKeyCode.Flag.capsLock : hardwareFlags & ~MacKeyCode.Flag.capsLock
        sendInput(.flagsChanged(
          timestamp: now, code: code, isDown: capsLockOn, flags: currentFlags))
      } else if let flag = MacKeyCode.modifierFlag(for: code) {
        hardwareFlags |= flag
        sendInput(.flagsChanged(timestamp: now, code: code, isDown: true, flags: currentFlags))
      } else if Self.isLocalShortcut(key.modifierFlags) {
        // Control-Command shortcuts belong to this app's menu, as on the Mac version.
        sendInput(.allKeysUp(timestamp: now))
        unhandled.insert(press)
      } else {
        heldKeys.insert(code)
        sendInput(.key(timestamp: now, code: code, isDown: true, flags: currentFlags, isRepeat: false))
        startRepeat(code)
      }
    }
    if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
  }

  override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    var unhandled = Set<UIPress>()
    for press in presses {
      guard let key = press.key, let code = MacKeyCode.fromHIDUsage(key.keyCode.rawValue) else {
        unhandled.insert(press)
        continue
      }
      keyUp(code)
    }
    if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
  }

  override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    var unhandled = Set<UIPress>()
    for press in presses {
      guard let key = press.key, let code = MacKeyCode.fromHIDUsage(key.keyCode.rawValue) else {
        unhandled.insert(press)
        continue
      }
      keyUp(code)
    }
    if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
  }

  static func isLocalShortcut(_ flags: UIKeyModifierFlags) -> Bool {
    flags.contains(.control) && flags.contains(.command)
  }

  private func keyUp(_ code: UInt16) {
    if code == MacKeyCode.capsLock { return }
    if let flag = MacKeyCode.modifierFlag(for: code) {
      hardwareFlags &= ~flag
      sendInput(.flagsChanged(timestamp: now, code: code, isDown: false, flags: currentFlags))
      return
    }
    guard heldKeys.remove(code) != nil else { return }
    stopRepeat()
    sendInput(.key(timestamp: now, code: code, isDown: false, flags: currentFlags, isRepeat: false))
    onActionFinished()
  }

  private var currentFlags: UInt64 { hardwareFlags | latchedFlags() }

  private func sendInput(_ event: InputEvent) {
    guard inputEnabled else { return }
    onInput?(event)
  }

  private func startRepeat(_ code: UInt16) {
    stopRepeat()
    let timer = Timer(timeInterval: 0.45, repeats: false) { [weak self] _ in
      guard let self else { return }
      self.repeatTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) {
        [weak self] _ in
        guard let self, self.heldKeys.contains(code) else { return }
        self.sendInput(.key(
          timestamp: self.now, code: code, isDown: true, flags: self.currentFlags, isRepeat: true))
      }
    }
    RunLoop.main.add(timer, forMode: .common)
    repeatTimer = timer
  }

  private func stopRepeat() {
    repeatTimer?.invalidate()
    repeatTimer = nil
  }

  /// Lets go of every key and button, for example when the view goes away.
  func releaseKeys() {
    stopRepeat()
    stopMomentum()
    heldKeys.removeAll()
    hardwareFlags = capsLockOn ? MacKeyCode.Flag.capsLock : 0
    pointerDown = nil
    dragging = false
    onInput?(.allKeysUp(timestamp: now))
  }

  // MARK: - Cursor image

  private static let cursorImage: UIImage = {
    let size = CGSize(width: 14, height: 22)
    return UIGraphicsImageRenderer(size: size).image { _ in
      let path = UIBezierPath()
      path.move(to: CGPoint(x: 1, y: 1))
      path.addLine(to: CGPoint(x: 1, y: 17))
      path.addLine(to: CGPoint(x: 5, y: 13.5))
      path.addLine(to: CGPoint(x: 8, y: 20))
      path.addLine(to: CGPoint(x: 10.5, y: 19))
      path.addLine(to: CGPoint(x: 7.5, y: 12.5))
      path.addLine(to: CGPoint(x: 12.5, y: 12.5))
      path.close()
      UIColor.black.setFill()
      path.fill()
      UIColor.white.setStroke()
      path.lineWidth = 1.2
      path.stroke()
    }
  }()
}
