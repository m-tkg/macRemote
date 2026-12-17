import Foundation

/// Tracks one timed interface-search session without depending on wall-clock time or UI state.
public struct InterfaceExplorationState {
  public enum Update: Equatable {
    case idle
    case exploring(secondsRemaining: Int)
    case found(interfaceName: String)
    case timedOut(originalSelection: String)
  }

  private let clock: () -> UInt64
  private var deadline: UInt64?
  private var originalSelection = "auto"
  private var foundInterfaces: [String: NetworkInterfaceKind] = [:]

  public init(clock: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }) {
    self.clock = clock
  }

  public var isActive: Bool { deadline != nil }

  public mutating func start(
    originalSelection: String, durationNanoseconds: UInt64 = 60_000_000_000
  ) {
    self.originalSelection = originalSelection
    deadline = clock() &+ durationNanoseconds
    foundInterfaces.removeAll(keepingCapacity: true)
  }

  public mutating func recordFound(interfaceName: String, kind: NetworkInterfaceKind) {
    guard isActive, kind != .unavailable else { return }
    foundInterfaces[interfaceName] = kind
  }

  public func preferredFoundInterface() -> String? {
    NetworkInterfaceSelection.preferredExplorationInterface(
      foundInterfaces.map { (name: $0.key, kind: $0.value) })
  }

  /// Ends after a peer is found and returns the highest-priority interface.
  public mutating func finishFound() -> String? {
    guard isActive, let selected = preferredFoundInterface() else { return nil }
    deadline = nil
    foundInterfaces.removeAll(keepingCapacity: true)
    return selected
  }

  /// Cancels and returns the interface selection that was active before exploration.
  public mutating func cancel() -> String? {
    guard isActive else { return nil }
    deadline = nil
    foundInterfaces.removeAll(keepingCapacity: true)
    return originalSelection
  }

  public mutating func update() -> Update {
    guard let deadline else { return .idle }
    let now = clock()
    guard now < deadline else {
      if let selected = preferredFoundInterface() {
        self.deadline = nil
        foundInterfaces.removeAll(keepingCapacity: true)
        return .found(interfaceName: selected)
      }
      self.deadline = nil
      foundInterfaces.removeAll(keepingCapacity: true)
      return .timedOut(originalSelection: originalSelection)
    }
    let remaining = deadline - now
    let seconds = Int((remaining + 999_999_999) / 1_000_000_000)
    return .exploring(secondsRemaining: seconds)
  }
}
