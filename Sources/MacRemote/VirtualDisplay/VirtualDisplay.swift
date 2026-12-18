import AppKit
import CoreGraphics
import Foundation
import Synchronization
import MacRemoteCore
import ScreenCaptureKit

public enum VirtualDisplayError: LocalizedError, CustomStringConvertible {
  case classesUnavailable
  case creationFailed
  case settingsApplicationFailed
  case displayConfigurationFailed(String)
  case mainDisplayNotSelected
  case activeDisplayTimeout
  case captureDisplayTimeout
  case captureContentFailed(String)
  case cancelled

  public var errorDescription: String? {
    switch self {
    case .classesUnavailable:
      NSLocalizedString("このmacOSでは仮想ディスプレイを利用できません", comment: "Virtual display unavailable")
    case .creationFailed:
      NSLocalizedString("仮想ディスプレイの作成に失敗しました", comment: "Virtual display creation failed")
    case .settingsApplicationFailed:
      NSLocalizedString("仮想ディスプレイの設定適用に失敗しました", comment: "Virtual display settings failed")
    case .displayConfigurationFailed(let reason):
      String(format: NSLocalizedString("表示構成の変更に失敗しました（%@）", comment: "Display configuration failed"), reason)
    case .mainDisplayNotSelected:
      NSLocalizedString("仮想ディスプレイがメインディスプレイになりませんでした", comment: "Virtual display not main")
    case .activeDisplayTimeout:
      NSLocalizedString("仮想ディスプレイがアクティブディスプレイ一覧に現れませんでした", comment: "Virtual display did not activate")
    case .captureDisplayTimeout:
      NSLocalizedString("5秒以内に仮想ディスプレイのSCDisplayが現れませんでした", comment: "Virtual display capture timeout")
    case .captureContentFailed(let reason):
      String(format: NSLocalizedString("画面一覧の取得に失敗しました（%@）", comment: "Display list failed"), reason)
    case .cancelled:
      NSLocalizedString("仮想ディスプレイの準備がキャンセルされました", comment: "Virtual display setup cancelled")
    }
  }

  public var description: String { errorDescription ?? NSLocalizedString("仮想ディスプレイのエラー", comment: "Virtual display error") }
}

public final class VirtualDisplay {
  public let displayID: CGDirectDisplayID
  private let originalOrigins: [DisplayOrigin]
  /// The runtime handle, until `destroy` takes it; nil afterwards.
  private let handle: Mutex<MRVirtualDisplayHandle?>

  public init(
    request: DisplayRequest,
    onTermination: (() -> Void)? = nil,
    isCancelled: () -> Bool = { false }
  ) throws {
    originalOrigins = try Self.activeOrigins()
    var runtimeError: NSError?
    guard
      let created = MRVirtualDisplayHandle(
        width: request.width, height: request.height, scale: request.scale,
        refreshRate: request.refreshRate, onTermination: { onTermination?() },
        error: &runtimeError)
    else { throw runtimeError ?? VirtualDisplayError.classesUnavailable }
    displayID = created.displayID
    handle = Mutex(created)
    guard displayID != 0 else { throw VirtualDisplayError.creationFailed }
    do {
      try Self.waitUntilActive(displayID, isCancelled: isCancelled)
      guard !isCancelled() else { throw VirtualDisplayError.cancelled }
      try configureVirtualDisplay(request: request)
      guard CGMainDisplayID() == displayID else {
        throw VirtualDisplayError.mainDisplayNotSelected
      }
      guard !isCancelled() else { throw VirtualDisplayError.cancelled }
    } catch {
      destroy()
      throw error
    }
  }

  deinit {
    destroy()
  }

  public func waitForCaptureDisplay() async throws -> SCDisplay {
    let deadline = Date().addingTimeInterval(5)
    repeat {
      try Task.checkCancellation()
      let content: SCShareableContent
      do {
        content = try await SCShareableContent.excludingDesktopWindows(
          false, onScreenWindowsOnly: true)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        throw VirtualDisplayError.captureContentFailed(error.localizedDescription)
      }
      if let found = content.displays.first(where: { $0.displayID == displayID }) { return found }
      try await Task.sleep(for: .milliseconds(100))
    } while Date() < deadline
    throw VirtualDisplayError.captureDisplayTimeout
  }

  public func destroy() {
    guard let oldHandle = handle.withLock({ handle in
      defer { handle = nil }
      return handle
    }) else { return }
    oldHandle.destroy()
    restoreOriginalLayout()
  }

  private func configureVirtualDisplay(request: DisplayRequest) throws {
    var config: CGDisplayConfigRef?
    let beginResult = CGBeginDisplayConfiguration(&config)
    guard beginResult == .success, let config else {
      throw VirtualDisplayError.displayConfigurationFailed(String(format: NSLocalizedString("開始コード %d", comment: "Display start status"), beginResult.rawValue))
    }

    let widthInPoints = CGFloat(request.width / UInt32(request.scale))
    let shifted = DisplayLayout.shiftedOrigins(
      originalOrigins, virtualDisplayWidth: widthInPoints)
    var result = CGConfigureDisplayOrigin(config, displayID, 0, 0)
    if result == .success {
      result = CGConfigureDisplayMirrorOfDisplay(config, displayID, kCGNullDirectDisplay)
    }
    for saved in shifted where result == .success {
      guard let x = Int32(exactly: saved.origin.x), let y = Int32(exactly: saved.origin.y) else {
        result = .failure
        break
      }
      result = CGConfigureDisplayOrigin(config, saved.displayID, x, y)
    }
    guard result == .success else {
      CGCancelDisplayConfiguration(config)
      throw VirtualDisplayError.displayConfigurationFailed(String(format: NSLocalizedString("適用準備コード %d", comment: "Display prepare status"), result.rawValue))
    }
    let completeResult = CGCompleteDisplayConfiguration(config, .forSession)
    guard completeResult == .success else {
      throw VirtualDisplayError.displayConfigurationFailed(String(format: NSLocalizedString("適用コード %d", comment: "Display apply status"), completeResult.rawValue))
    }
  }

  private func restoreOriginalLayout() {
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success, let config else { return }
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success else {
      CGCancelDisplayConfiguration(config)
      return
    }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
      CGCancelDisplayConfiguration(config)
      return
    }
    let connected = Set(ids.prefix(Int(count)))
    for saved in DisplayLayout.originsToRestore(
      originalOrigins, connectedDisplayIDs: connected)
    {
      guard let x = Int32(exactly: saved.origin.x), let y = Int32(exactly: saved.origin.y) else {
        continue
      }
      _ = CGConfigureDisplayOrigin(config, saved.displayID, x, y)
    }
    _ = CGCompleteDisplayConfiguration(config, .forSession)
  }

  private static func activeOrigins() throws -> [DisplayOrigin] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success else {
      throw VirtualDisplayError.displayConfigurationFailed(NSLocalizedString("ディスプレイ一覧を取得できません", comment: "Could not get display list"))
    }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
      throw VirtualDisplayError.displayConfigurationFailed(NSLocalizedString("ディスプレイ一覧を取得できません", comment: "Could not get display list"))
    }
    return ids.prefix(Int(count)).map {
      DisplayOrigin(displayID: $0, origin: CGDisplayBounds($0).origin)
    }
  }

  private static func waitUntilActive(
    _ displayID: CGDirectDisplayID, isCancelled: () -> Bool
  ) throws {
    let deadline = Date().addingTimeInterval(5)
    repeat {
      guard !isCancelled() else { throw VirtualDisplayError.cancelled }
      var count: UInt32 = 0
      if CGGetActiveDisplayList(0, nil, &count) == .success {
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        if CGGetActiveDisplayList(count, &ids, &count) == .success,
          ids.prefix(Int(count)).contains(displayID)
        {
          return
        }
      }
      Thread.sleep(forTimeInterval: 0.05)
    } while Date() < deadline
    throw VirtualDisplayError.activeDisplayTimeout
  }
}
