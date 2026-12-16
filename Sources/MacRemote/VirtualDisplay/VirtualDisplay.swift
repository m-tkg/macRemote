import AppKit
import CoreGraphics
import Foundation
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
      "このmacOSでは仮想ディスプレイを利用できません"
    case .creationFailed:
      "仮想ディスプレイの作成に失敗しました"
    case .settingsApplicationFailed:
      "仮想ディスプレイの設定適用に失敗しました"
    case .displayConfigurationFailed(let reason):
      "表示構成の変更に失敗しました（\(reason)）"
    case .mainDisplayNotSelected:
      "仮想ディスプレイがメインディスプレイになりませんでした"
    case .activeDisplayTimeout:
      "仮想ディスプレイがアクティブディスプレイ一覧に現れませんでした"
    case .captureDisplayTimeout:
      "5秒以内に仮想ディスプレイのSCDisplayが現れませんでした"
    case .captureContentFailed(let reason):
      "画面一覧の取得に失敗しました（\(reason)）"
    case .cancelled:
      "仮想ディスプレイの準備がキャンセルされました"
    }
  }

  public var description: String { errorDescription ?? "仮想ディスプレイのエラー" }
}

public final class VirtualDisplay {
  public let displayID: CGDirectDisplayID
  private let originalOrigins: [DisplayOrigin]
  private let lock = NSLock()
  private var handle: MRVirtualDisplayHandle?
  private var destroyed = false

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
    guard displayID != 0 else { throw VirtualDisplayError.creationFailed }
    handle = created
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
    lock.lock()
    guard !destroyed else {
      lock.unlock()
      return
    }
    destroyed = true
    let oldHandle = handle
    handle = nil
    lock.unlock()
    oldHandle?.destroy()
    restoreOriginalLayout()
  }

  private func configureVirtualDisplay(request: DisplayRequest) throws {
    var config: CGDisplayConfigRef?
    let beginResult = CGBeginDisplayConfiguration(&config)
    guard beginResult == .success, let config else {
      throw VirtualDisplayError.displayConfigurationFailed("開始コード \(beginResult.rawValue)")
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
      throw VirtualDisplayError.displayConfigurationFailed("適用準備コード \(result.rawValue)")
    }
    let completeResult = CGCompleteDisplayConfiguration(config, .forSession)
    guard completeResult == .success else {
      throw VirtualDisplayError.displayConfigurationFailed("適用コード \(completeResult.rawValue)")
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
      throw VirtualDisplayError.displayConfigurationFailed("ディスプレイ一覧を取得できません")
    }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
      throw VirtualDisplayError.displayConfigurationFailed("ディスプレイ一覧を取得できません")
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
