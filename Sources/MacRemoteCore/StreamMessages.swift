import Foundation

/// Compression methods supported by the screen stream protocol.
public enum TileCompression: UInt8, Equatable {
  /// Raw BGRA bytes.
  case none = 0
  /// LZ4 bytes from Apple's Compression framework.
  case lz4 = 1
}

/// Stream dimensions and fixed pixel format announced before video frames.
public struct StreamStart: Equatable {
  /// Stream width in pixels.
  public let width: UInt32
  /// Stream height in pixels.
  public let height: UInt32
  /// Preferred per-tile compression method.
  public let compression: TileCompression

  /// Creates a BGRA, Display P3 stream with 64-pixel tiles.
  public init(width: UInt32, height: UInt32, compression: TileCompression = .none) throws {
    guard width > 0, height > 0, width <= 16384, height <= 16384 else {
      throw RemoteError.invalidRecord
    }
    self.width = width
    self.height = height
    self.compression = compression
  }

  /// Encodes the fixed stream metadata.
  public var encoded: Data {
    var data = Data()
    data.appendBE(width)
    data.appendBE(height)
    data.append(contentsOf: [0, 0, 64, compression.rawValue])
    return data
  }

  /// Decodes and validates stream metadata.
  public static func decode(_ data: Data) throws -> StreamStart {
    let bytes = [UInt8](data)
    guard bytes.count == 12, bytes[8] == 0, bytes[9] == 0, bytes[10] == 64,
      let compression = TileCompression(rawValue: bytes[11])
    else {
      throw RemoteError.invalidRecord
    }
    return try StreamStart(
      width: videoRead32(bytes, 0), height: videoRead32(bytes, 4), compression: compression)
  }
}

/// One tile's encoded bytes, addressed by row-major tile index.
public struct TileRecord: Equatable {
  /// Row-major tile index.
  public let index: UInt32
  /// Actual encoding used for this tile.
  public let compression: TileCompression
  /// Encoded tile bytes.
  public let bytes: Data

  /// Creates a tile record.
  public init(index: UInt32, compression: TileCompression, bytes: Data) {
    self.index = index
    self.compression = compression
    self.bytes = bytes
  }
}

/// One video-channel fragment containing complete tile records.
public struct VideoFragment: Equatable {
  /// Largest encoded fragment accepted by the encrypted record layer.
  public static let maximumEncodedBytes = RecordCipher.maximumPayloadBytes
  /// Frame identifier.
  public let frame: UInt32
  /// Zero-based fragment index within the frame.
  public let index: UInt16
  /// Whether this is the final fragment of the frame.
  public let isLast: Bool
  /// Sender's monotonic capture time, meaningful on the first fragment.
  public let captureTimeNanoseconds: UInt64

  private let packet: Data

  /// Complete tile records in this fragment. Accessing them copies each tile's bytes.
  public var tiles: [TileRecord] {
    var result: [TileRecord] = []
    try? forEachTile { index, compression, bytes in
      result.append(
        TileRecord(
          index: index, compression: compression,
          bytes: Data(bytes)))
    }
    return result
  }

  /// Creates a fragment from tile records.
  public init(
    frame: UInt32, index: UInt16, isLast: Bool, captureTimeNanoseconds: UInt64, tiles: [TileRecord]
  ) {
    self.frame = frame
    self.index = index
    self.isLast = isLast
    self.captureTimeNanoseconds = captureTimeNanoseconds
    var data = Data(count: 15)
    data[0..<4] = withUnsafeBytes(of: frame.bigEndian) { Data($0) }
    data[4..<6] = withUnsafeBytes(of: index.bigEndian) { Data($0) }
    data[6] = isLast ? 1 : 0
    data[7..<15] = withUnsafeBytes(of: captureTimeNanoseconds.bigEndian) { Data($0) }
    for tile in tiles {
      data.appendBE(tile.index)
      data.append(tile.compression.rawValue)
      data.appendBE(UInt32(tile.bytes.count))
      data.append(tile.bytes)
    }
    packet = data
  }

  /// The serialized header and tile records.
  public var encoded: Data { packet }

  /// Counts tile records without allocating tile payload values.
  public var tileCount: Int {
    var count = 0
    try? forEachTile { _, _, _ in count += 1 }
    return count
  }

  /// Parses a fragment and rejects malformed records.
  public static func decode(_ data: Data) throws -> VideoFragment {
    guard data.count >= 15, data.count <= maximumEncodedBytes else {
      throw RemoteError.invalidRecord
    }
    let fields = data.withUnsafeBytes { bytes -> (UInt32, UInt16, Bool, UInt64)? in
      guard let base = bytes.baseAddress, bytes[6] <= 1 else { return nil }
      return (
        videoRead32(base, 0), videoRead16(base, 4), bytes[6] == 1,
        videoRead64(base, 7)
      )
    }
    guard let fields else { throw RemoteError.invalidRecord }
    let fragment = VideoFragment(
      frame: fields.0, index: fields.1, isLast: fields.2,
      captureTimeNanoseconds: fields.3, packet: data)
    try fragment.forEachTile { _, _, _ in }
    return fragment
  }

  /// Creates a fragment from a complete, already serialized packet.
  init(
    frame: UInt32, index: UInt16, isLast: Bool, captureTimeNanoseconds: UInt64, packet: Data
  ) {
    self.frame = frame
    self.index = index
    self.isLast = isLast
    self.captureTimeNanoseconds = captureTimeNanoseconds
    self.packet = packet
  }

  /// Visits tile payload slices without allocating per-tile Data values.
  func forEachTile(
    _ body: (UInt32, TileCompression, UnsafeRawBufferPointer) throws -> Void
  ) throws {
    try packet.withUnsafeBytes { bytes in
      try forEachTile(in: bytes) { index, compression, offset, length in
        guard let base = bytes.baseAddress else { throw RemoteError.invalidRecord }
        try body(
          index, compression,
          UnsafeRawBufferPointer(start: base.advanced(by: offset), count: length))
      }
    }
  }

  func forEachTile(
    in bytes: UnsafeRawBufferPointer,
    _ body: (UInt32, TileCompression, Int, Int) throws -> Void
  ) throws {
    guard bytes.count >= 15, let base = bytes.baseAddress else {
      throw RemoteError.invalidRecord
    }
    var offset = 15
    while offset < bytes.count {
      guard bytes.count - offset >= 9 else { throw RemoteError.invalidRecord }
      let index = videoRead32(base, offset)
      guard
        let compression = TileCompression(
          rawValue: base.load(fromByteOffset: offset + 4, as: UInt8.self))
      else {
        throw RemoteError.invalidRecord
      }
      let length = Int(videoRead32(base, offset + 5))
      offset += 9
      guard length <= bytes.count - offset else { throw RemoteError.invalidRecord }
      try body(index, compression, offset, length)
      offset += length
    }
  }

  func withUnsafePacketBytes<T>(_ body: (UnsafeRawBufferPointer) throws -> T) rethrows -> T {
    try packet.withUnsafeBytes(body)
  }

  public static func == (lhs: VideoFragment, rhs: VideoFragment) -> Bool {
    lhs.packet == rhs.packet
  }
}

private func videoRead16(_ bytes: UnsafeRawPointer, _ offset: Int) -> UInt16 {
  (UInt16(bytes.load(fromByteOffset: offset, as: UInt8.self)) << 8)
    | UInt16(bytes.load(fromByteOffset: offset + 1, as: UInt8.self))
}

private func videoRead32(_ bytes: UnsafeRawPointer, _ offset: Int) -> UInt32 {
  (UInt32(bytes.load(fromByteOffset: offset, as: UInt8.self)) << 24)
    | (UInt32(bytes.load(fromByteOffset: offset + 1, as: UInt8.self)) << 16)
    | (UInt32(bytes.load(fromByteOffset: offset + 2, as: UInt8.self)) << 8)
    | UInt32(bytes.load(fromByteOffset: offset + 3, as: UInt8.self))
}

private func videoRead32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
  (UInt32(bytes[offset]) << 24) | (UInt32(bytes[offset + 1]) << 16)
    | (UInt32(bytes[offset + 2]) << 8) | UInt32(bytes[offset + 3])
}

private func videoRead64(_ bytes: UnsafeRawPointer, _ offset: Int) -> UInt64 {
  var result: UInt64 = 0
  for index in 0..<8 {
    result = (result << 8) | UInt64(bytes.load(fromByteOffset: offset + index, as: UInt8.self))
  }
  return result
}
