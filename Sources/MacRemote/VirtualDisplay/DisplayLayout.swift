import CoreGraphics

public struct DisplayOrigin: Equatable {
  public let displayID: UInt32
  public let origin: CGPoint

  public init(displayID: UInt32, origin: CGPoint) {
    self.displayID = displayID
    self.origin = origin
  }
}

public enum DisplayLayout {
  public static func shiftedOrigins(
    _ origins: [DisplayOrigin], virtualDisplayWidth: CGFloat
  ) -> [DisplayOrigin] {
    guard let minimumX = origins.map({ $0.origin.x }).min() else { return [] }
    let shift = max(0, virtualDisplayWidth - minimumX)
    return origins.map {
      DisplayOrigin(
        displayID: $0.displayID,
        origin: CGPoint(x: $0.origin.x + shift, y: $0.origin.y))
    }
  }

  public static func originsToRestore(
    _ savedOrigins: [DisplayOrigin], connectedDisplayIDs: Set<UInt32>
  ) -> [DisplayOrigin] {
    savedOrigins.filter { connectedDisplayIDs.contains($0.displayID) }
  }
}
