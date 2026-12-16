import Foundation

public struct DisplayRequest: Equatable {
  public let width: UInt32
  public let height: UInt32
  public let scale: UInt8
  public let refreshRate: UInt16

  public init(width: UInt32, height: UInt32, scale: UInt8, refreshRate: UInt16) throws {
    guard width > 0, width <= 16384, height > 0, height <= 16384,
      scale == 1 || scale == 2, width >= UInt32(scale), height >= UInt32(scale),
      width % UInt32(scale) == 0, height % UInt32(scale) == 0,
      refreshRate > 0, refreshRate <= 240
    else { throw RemoteError.invalidRecord }
    self.width = width
    self.height = height
    self.scale = scale
    self.refreshRate = refreshRate
  }

  var encoded: Data {
    var data = Data()
    data.appendBE(width)
    data.appendBE(height)
    data.append(scale)
    data.appendBE(refreshRate)
    return data
  }

  static func decode(_ data: Data) throws -> DisplayRequest {
    let bytes = [UInt8](data)
    guard bytes.count == 11 else { throw RemoteError.invalidRecord }
    return try DisplayRequest(
      width: readDisplayUInt32(bytes, 0), height: readDisplayUInt32(bytes, 4), scale: bytes[8],
      refreshRate: UInt16(bytes[9]) << 8 | UInt16(bytes[10]))
  }
}

private func readDisplayUInt32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
  bytes[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
}
