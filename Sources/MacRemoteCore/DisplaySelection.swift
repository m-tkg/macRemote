import Foundation

public struct DisplayDescriptor: Equatable, Identifiable {
  public let id: UInt32
  public let pixelWidth: UInt32
  public let pixelHeight: UInt32
  public let isMain: Bool
  public let name: String

  public init(
    id: UInt32, pixelWidth: UInt32, pixelHeight: UInt32, isMain: Bool, name: String
  ) throws {
    guard id != 0, pixelWidth > 0, pixelWidth <= 16384,
      pixelHeight > 0, pixelHeight <= 16384,
      !name.isEmpty, name.utf8.count <= 64
    else { throw RemoteError.invalidRecord }
    self.id = id
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
    self.isMain = isMain
    self.name = name
  }
}

public struct DisplayList: Equatable {
  public static let maximumCount = 16
  public let displays: [DisplayDescriptor]

  public init(displays: [DisplayDescriptor]) throws {
    guard !displays.isEmpty, displays.count <= Self.maximumCount,
      Set(displays.map(\.id)).count == displays.count,
      displays.filter(\.isMain).count <= 1
    else { throw RemoteError.invalidRecord }
    self.displays = displays
  }

  var encoded: Data {
    var data = Data([UInt8(displays.count)])
    for display in displays {
      let name = Array(display.name.utf8)
      data.appendBE(display.id)
      data.appendBE(display.pixelWidth)
      data.appendBE(display.pixelHeight)
      data.append(display.isMain ? 1 : 0)
      data.append(UInt8(name.count))
      data.append(contentsOf: name)
    }
    return data
  }

  static func decode(_ data: Data) throws -> DisplayList {
    let bytes = [UInt8](data)
    guard let count = bytes.first, count > 0, count <= maximumCount else {
      throw RemoteError.invalidRecord
    }
    var offset = 1
    var displays: [DisplayDescriptor] = []
    for _ in 0..<count {
      guard bytes.count - offset >= 14 else { throw RemoteError.invalidRecord }
      let id = displayReadUInt32(bytes, offset)
      let width = displayReadUInt32(bytes, offset + 4)
      let height = displayReadUInt32(bytes, offset + 8)
      let mainByte = bytes[offset + 12]
      let nameLength = Int(bytes[offset + 13])
      offset += 14
      guard mainByte <= 1, nameLength > 0, nameLength <= 64,
        nameLength <= bytes.count - offset,
        let name = String(bytes: bytes[offset..<offset + nameLength], encoding: .utf8)
      else { throw RemoteError.invalidRecord }
      displays.append(
        try DisplayDescriptor(
          id: id, pixelWidth: width, pixelHeight: height, isMain: mainByte == 1, name: name))
      offset += nameLength
    }
    guard offset == bytes.count else { throw RemoteError.invalidRecord }
    return try DisplayList(displays: displays)
  }
}

public enum DisplaySelection: Hashable {
  case physical(displayID: UInt32)
  case virtual

  var encoded: Data {
    switch self {
    case .physical(let displayID):
      var data = Data([0])
      data.appendBE(displayID)
      return data
    case .virtual:
      var data = Data([1])
      data.appendBE(UInt32(0))
      return data
    }
  }

  static func decode(_ data: Data) throws -> DisplaySelection {
    let bytes = [UInt8](data)
    guard bytes.count == 5 else { throw RemoteError.invalidRecord }
    let displayID = displayReadUInt32(bytes, 1)
    switch bytes[0] {
    case 0 where displayID != 0:
      return .physical(displayID: displayID)
    case 1 where displayID == 0:
      return .virtual
    default:
      throw RemoteError.invalidRecord
    }
  }
}

public enum DisplayPreference: Equatable {
  case physical(name: String, pixelWidth: UInt32, pixelHeight: UInt32)
  case virtual
}

public enum DisplaySelectionResolver {
  /// The display a new session starts on. It is always an existing screen, so connecting never
  /// adds a display to the Secondary; the virtual display is used only when chosen during a session.
  public static func initial(
    from list: DisplayList, previous: DisplayPreference?
  ) -> DisplaySelection {
    if case .physical(let name, let width, let height)? = previous,
      let display = list.displays.first(where: {
        $0.name == name && $0.pixelWidth == width && $0.pixelHeight == height
      })
    {
      return .physical(displayID: display.id)
    }
    return mainDisplay(in: list)
  }

  public static func valid(
    _ selection: DisplaySelection, in list: DisplayList
  ) -> DisplaySelection {
    guard case .physical(let displayID) = selection else { return .virtual }
    guard list.displays.contains(where: { $0.id == displayID }) else {
      return mainDisplay(in: list)
    }
    return selection
  }

  public static func preference(
    for selection: DisplaySelection, in list: DisplayList
  ) -> DisplayPreference? {
    switch selection {
    case .virtual:
      return .virtual
    case .physical(let displayID):
      guard let display = list.displays.first(where: { $0.id == displayID }) else { return nil }
      return .physical(
        name: display.name, pixelWidth: display.pixelWidth, pixelHeight: display.pixelHeight)
    }
  }

  private static func mainDisplay(in list: DisplayList) -> DisplaySelection {
    .physical(displayID: list.displays.first(where: \.isMain)?.id ?? list.displays[0].id)
  }
}

public struct DisplaySelectionState: Equatable {
  public private(set) var selection: DisplaySelection?
  public private(set) var revision: UInt64 = 0

  public init(selection: DisplaySelection? = nil) {
    self.selection = selection
  }

  @discardableResult
  public mutating func choose(
    _ requested: DisplaySelection, from list: DisplayList
  ) -> DisplaySelection {
    revision &+= 1
    let resolved = DisplaySelectionResolver.valid(requested, in: list)
    selection = resolved
    return resolved
  }

  @discardableResult
  public mutating func updateDisplays(_ list: DisplayList) -> DisplaySelection? {
    guard let selection else { return nil }
    let resolved = DisplaySelectionResolver.valid(selection, in: list)
    guard resolved != selection else { return nil }
    revision &+= 1
    self.selection = resolved
    return resolved
  }

  public func accepts(revision: UInt64) -> Bool {
    revision == self.revision
  }

  public var requiresVirtualDisplay: Bool {
    selection == .virtual
  }

  public func transition(
    to requested: DisplaySelection, in list: DisplayList
  ) -> DisplaySelectionTransition {
    DisplaySelectionTransition(
      previous: selection,
      current: DisplaySelectionResolver.valid(requested, in: list))
  }
}

public struct DisplaySelectionTransition: Equatable {
  public let previous: DisplaySelection?
  public let current: DisplaySelection

  public init(previous: DisplaySelection?, current: DisplaySelection) {
    self.previous = previous
    self.current = current
  }

  public var createsVirtualDisplay: Bool {
    current == .virtual && previous != .virtual
  }

  public var destroysVirtualDisplay: Bool {
    previous == .virtual && current != .virtual
  }
}

private func displayReadUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
  bytes[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
}
