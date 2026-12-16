import AppKit
import IOSurface
import SwiftUI

struct RemoteDisplaySurface: NSViewRepresentable {
  let presenter: RemoteSurfacePresenter

  func makeNSView(context: Context) -> SurfaceView {
    let view = SurfaceView()
    presenter.attach(view)
    return view
  }

  func updateNSView(_ nsView: SurfaceView, context: Context) {
    presenter.attach(nsView)
  }
}

final class RemoteSurfacePresenter {
  private weak var view: SurfaceView?
  private var pending: (IOSurface, () -> Void)?

  func attach(_ view: SurfaceView) {
    self.view = view
    if let pending {
      self.pending = nil
      display(pending.0, onApplied: pending.1)
    }
  }

  func display(_ surface: IOSurface, onApplied: @escaping () -> Void) {
    DispatchQueue.main.async { [weak self] in
      guard let self else { return }
      guard let view = self.view else {
        self.pending = (surface, onApplied)
        return
      }
      view.display(surface, onApplied: onApplied)
    }
  }

  func clear() {
    pending = nil
    view?.display(nil, onApplied: {})
  }
}

final class SurfaceView: NSView {
  private var surface: IOSurface?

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
