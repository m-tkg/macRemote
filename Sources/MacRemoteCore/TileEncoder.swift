import Compression
import Darwin
import Dispatch
import Foundation

/// Compares captured BGRA frames and creates bounded video fragments.
public final class TileEncoder {
  /// Source image width in pixels.
  public let width: Int
  /// Source image height in pixels.
  public let height: Int
  /// Input row stride in bytes.
  public let bytesPerRow: Int
  /// Edge length of square tiles in pixels.
  public let tileSize: Int

  private var grid: TileGrid
  private let referenceBytesPerRow: Int
  private let reference: UnsafeMutableRawPointer
  private let changedTiles: UnsafeMutablePointer<UInt8>
  private let tileScratch: UnsafeMutablePointer<UInt8>
  private let compressionScratch: UnsafeMutablePointer<UInt8>
  private let scratchCapacity: Int
  private let compressionCapacity: Int
  private let outputScratch: UnsafeMutableRawPointer
  private var lastFullScan: UInt64 = 0
  private var hasReference = false

  /// Creates an encoder with a private, 64-byte-aligned reference image.
  public init(width: Int, height: Int, bytesPerRow: Int, tileSize: Int = 64) throws {
    guard width > 0, height > 0, width <= 16384, height <= 16384,
      bytesPerRow >= width * 4, tileSize == 64, height <= Int.max / bytesPerRow
    else {
      throw RemoteError.invalidRecord
    }
    let grid = try TileGrid(width: width, height: height, tileSize: tileSize)
    let rowBytes = width * 4
    guard rowBytes <= Int.max - 63 else { throw RemoteError.invalidRecord }
    let alignedRowBytes = (rowBytes + 63) & ~63
    guard height <= Int.max / alignedRowBytes else { throw RemoteError.invalidRecord }
    let referenceSize = height * alignedRowBytes
    let maxTileBytes = min(tileSize, width) * min(tileSize, height) * 4
    let compressCapacity = maxTileBytes + maxTileBytes / 255 + 64
    let frameBytes = rowBytes * height
    guard grid.count <= (Int.max - frameBytes - 15) / 24 else {
      throw RemoteError.invalidRecord
    }
    let outputSize = max(4 * 1024 * 1024, frameBytes + grid.count * 24 + 15)

    var reference: UnsafeMutableRawPointer?
    var tiles: UnsafeMutableRawPointer?
    var compressed: UnsafeMutableRawPointer?
    var output: UnsafeMutableRawPointer?
    let result1 = posix_memalign(&reference, 64, referenceSize)
    let result2 = posix_memalign(&tiles, 64, maxTileBytes)
    let result3 = posix_memalign(&compressed, 64, compressCapacity)
    let result4 = posix_memalign(&output, 64, outputSize)
    guard result1 == 0, result2 == 0, result3 == 0, result4 == 0,
      let reference, let tiles, let compressed, let output
    else {
      free(reference)
      free(tiles)
      free(compressed)
      free(output)
      throw RemoteError.invalidRecord
    }

    memset(reference, 0, referenceSize)
    self.width = width
    self.height = height
    self.bytesPerRow = bytesPerRow
    self.tileSize = tileSize
    self.grid = grid
    self.grid.markAll()
    referenceBytesPerRow = alignedRowBytes
    self.reference = reference
    changedTiles = .allocate(capacity: grid.count)
    changedTiles.initialize(repeating: 0, count: grid.count)
    tileScratch = tiles.bindMemory(to: UInt8.self, capacity: maxTileBytes)
    compressionScratch = compressed.bindMemory(to: UInt8.self, capacity: compressCapacity)
    scratchCapacity = maxTileBytes
    compressionCapacity = compressCapacity
    outputScratch = output
  }

  deinit {
    changedTiles.deinitialize(count: grid.count)
    changedTiles.deallocate()
    free(reference)
    free(UnsafeMutableRawPointer(tileScratch))
    free(UnsafeMutableRawPointer(compressionScratch))
    free(outputScratch)
  }

  /// Adds dirty rectangles; missing, invalid, or excessive metadata marks the full image.
  public func accumulateDirtyRects(_ rectangles: [CGRect]?, invalid: Bool = false) {
    grid.mark(rectangles, invalid: invalid)
  }

  /// Marks a dropped capture's dirty area for comparison in the next encoded frame.
  public func dropFrame(dirtyRects: [CGRect]?) {
    grid.mark(dirtyRects)
  }

  /// Compares candidate tiles and returns fragments within the record payload limit.
  public func encode(
    baseAddress: UnsafeRawPointer,
    frame: UInt32,
    captureTimeNanoseconds: UInt64,
    compression: TileCompression = .none,
    nowNanoseconds: UInt64 = DispatchTime.now().uptimeNanoseconds,
    maxFragmentBytes: Int = VideoFragment.maximumEncodedBytes
  ) throws -> [VideoFragment] {
    let fragmentLimit = min(maxFragmentBytes, VideoFragment.maximumEncodedBytes)
    guard fragmentLimit > 15, compression == .none || compression == .lz4 else {
      throw RemoteError.invalidRecord
    }
    let largestTileBytes = min(tileSize, width) * min(tileSize, height) * 4
    guard largestTileBytes + 24 <= fragmentLimit else { throw RemoteError.invalidRecord }
    if nowNanoseconds &- lastFullScan >= 1_000_000_000 {
      grid.markAll()
      lastFullScan = nowNanoseconds
    }
    let candidateCount = grid.markedCount
    guard candidateCount > 0 else { return [] }
    memset(changedTiles, 0, grid.count)

    let processRow: (Int) -> Void = { [self] tileRow in
      for column in 0..<grid.columns {
        let index = tileRow * grid.columns + column
        guard grid.contains(index) else { continue }
        let x = column * tileSize
        let y = tileRow * tileSize
        let tileWidth = min(tileSize, width - x)
        let tileHeight = min(tileSize, height - y)
        var differs = false
        for row in 0..<tileHeight {
          let input = baseAddress.advanced(by: (y + row) * bytesPerRow + x * 4)
          let old = reference.advanced(by: (y + row) * referenceBytesPerRow + x * 4)
          if !hasReference || memcmp(input, old, tileWidth * 4) != 0 {
            differs = true
            break
          }
        }
        guard differs else { continue }
        changedTiles[index] = 1
      }
    }

    if candidateCount >= 32 {
      DispatchQueue.concurrentPerform(iterations: grid.rows, execute: processRow)
    } else {
      for row in 0..<grid.rows { processRow(row) }
    }
    if compression == .none {
      let fragments = try encodeRawTiles(
        baseAddress: baseAddress, frame: frame,
        captureTimeNanoseconds: captureTimeNanoseconds, fragmentLimit: fragmentLimit)
      updateReference(baseAddress)
      grid.clear()
      return fragments
    }

    var fragments: [VideoFragment] = []
    var fragmentIndex: UInt16 = 0
    var cursor = 15
    for index in 0..<grid.count where grid.contains(index) && changedTiles[index] != 0 {
      let column = index % grid.columns
      let tileRow = index / grid.columns
      let x = column * tileSize
      let y = tileRow * tileSize
      let tileWidth = min(tileSize, width - x)
      let tileHeight = min(tileSize, height - y)
      let rawLength = tileWidth * tileHeight * 4
      guard rawLength <= scratchCapacity else { throw RemoteError.invalidRecord }

      // Compression stays serial because this encoder owns one reusable scratch pair.
      var actualCompression = TileCompression.none
      var payloadLength = rawLength
      if compression == .lz4 {
        copyTile(
          from: baseAddress, x: x, y: y, tileWidth: tileWidth, tileHeight: tileHeight,
          destination: UnsafeMutableRawPointer(tileScratch))
        let compressedLength = compression_encode_buffer(
          compressionScratch,
          compressionCapacity,
          tileScratch,
          rawLength,
          nil,
          COMPRESSION_LZ4)
        if compressedLength > 0, compressedLength < rawLength {
          actualCompression = .lz4
          payloadLength = compressedLength
        }
      }

      let recordLength = 9 + payloadLength
      guard recordLength + 15 <= fragmentLimit else { throw RemoteError.invalidRecord }
      if cursor + recordLength > fragmentLimit {
        guard fragmentIndex < UInt16.max else { throw RemoteError.invalidRecord }
        appendHeader(
          to: outputScratch, frame: frame, index: fragmentIndex, isLast: false,
          timestamp: captureTimeNanoseconds)
        fragments.append(
          makeFragment(
            outputScratch, count: cursor, frame: frame, index: fragmentIndex, isLast: false,
            timestamp: captureTimeNanoseconds))
        fragmentIndex += 1
        cursor = 15
      }

      storeBE(UInt32(index), at: outputScratch, offset: cursor)
      outputScratch.storeBytes(
        of: actualCompression.rawValue, toByteOffset: cursor + 4, as: UInt8.self)
      storeBE(UInt32(payloadLength), at: outputScratch, offset: cursor + 5)
      let payload = outputScratch.advanced(by: cursor + 9)
      if actualCompression == .lz4 {
        memcpy(payload, UnsafeRawPointer(compressionScratch), payloadLength)
      } else {
        if compression == .lz4 {
          memcpy(payload, UnsafeRawPointer(tileScratch), payloadLength)
        } else {
          copyTile(
            from: baseAddress, x: x, y: y, tileWidth: tileWidth, tileHeight: tileHeight,
            destination: payload)
        }
      }
      cursor += recordLength
    }

    guard cursor > 15 else {
      grid.clear()
      return []
    }
    appendHeader(
      to: outputScratch, frame: frame, index: fragmentIndex, isLast: true,
      timestamp: captureTimeNanoseconds)
    fragments.append(
      makeFragment(
        outputScratch, count: cursor, frame: frame, index: fragmentIndex, isLast: true,
        timestamp: captureTimeNanoseconds))
    updateReference(baseAddress)
    grid.clear()
    return fragments
  }

  private func copyTile(
    from source: UnsafeRawPointer,
    x: Int,
    y: Int,
    tileWidth: Int,
    tileHeight: Int,
    destination: UnsafeMutableRawPointer
  ) {
    for row in 0..<tileHeight {
      let src = source.advanced(by: (y + row) * bytesPerRow + x * 4)
      let dst = destination.advanced(by: row * tileWidth * 4)
      memcpy(dst, src, tileWidth * 4)
    }
  }

  private func updateReference(_ baseAddress: UnsafeRawPointer) {
    for index in 0..<grid.count where changedTiles[index] != 0 {
      let column = index % grid.columns
      let tileRow = index / grid.columns
      let x = column * tileSize
      let y = tileRow * tileSize
      let tileWidth = min(tileSize, width - x)
      let tileHeight = min(tileSize, height - y)
      for row in 0..<tileHeight {
        let input = baseAddress.advanced(by: (y + row) * bytesPerRow + x * 4)
        let old = reference.advanced(by: (y + row) * referenceBytesPerRow + x * 4)
        memcpy(old, input, tileWidth * 4)
      }
    }
    hasReference = true
  }

  private func encodeRawTiles(
    baseAddress: UnsafeRawPointer,
    frame: UInt32,
    captureTimeNanoseconds: UInt64,
    fragmentLimit: Int
  ) throws -> [VideoFragment] {
    var recordOffsets = [Int](repeating: 0, count: grid.count)
    var ranges: [(start: Int, end: Int, index: UInt16, isLast: Bool)] = []
    var fragmentStart = 0
    var cursor = 15
    var fragmentIndex: UInt16 = 0

    for tileIndex in 0..<grid.count where grid.contains(tileIndex) && changedTiles[tileIndex] != 0 {
      let column = tileIndex % grid.columns
      let tileRow = tileIndex / grid.columns
      let x = column * tileSize
      let y = tileRow * tileSize
      let tileWidth = min(tileSize, width - x)
      let tileHeight = min(tileSize, height - y)
      let payloadLength = tileWidth * tileHeight * 4
      let recordLength = 9 + payloadLength
      guard recordLength + 15 <= fragmentLimit else { throw RemoteError.invalidRecord }
      if cursor - fragmentStart + recordLength > fragmentLimit {
        guard fragmentIndex < UInt16.max else { throw RemoteError.invalidRecord }
        ranges.append((fragmentStart, cursor, fragmentIndex, false))
        fragmentIndex += 1
        fragmentStart = cursor
        cursor += 15
      }

      recordOffsets[tileIndex] = cursor
      storeBE(UInt32(tileIndex), at: outputScratch, offset: cursor)
      outputScratch.storeBytes(
        of: TileCompression.none.rawValue, toByteOffset: cursor + 4, as: UInt8.self)
      storeBE(UInt32(payloadLength), at: outputScratch, offset: cursor + 5)
      cursor += recordLength
    }

    guard cursor > fragmentStart + 15 else { return [] }
    ranges.append((fragmentStart, cursor, fragmentIndex, true))
    let offsets = recordOffsets
    let copyRow: (Int) -> Void = { [self] tileRow in
      for column in 0..<grid.columns {
        let tileIndex = tileRow * grid.columns + column
        guard offsets[tileIndex] != 0 else { continue }
        let x = column * tileSize
        let y = tileRow * tileSize
        let tileWidth = min(tileSize, width - x)
        let tileHeight = min(tileSize, height - y)
        let destination = outputScratch.advanced(by: offsets[tileIndex] + 9)
        for row in 0..<tileHeight {
          let source = baseAddress.advanced(by: (y + row) * bytesPerRow + x * 4)
          memcpy(destination.advanced(by: row * tileWidth * 4), source, tileWidth * 4)
        }
      }
    }
    let changedCount = (0..<grid.count).reduce(0) { $0 + Int(changedTiles[$1]) }
    if changedCount >= 32 {
      DispatchQueue.concurrentPerform(iterations: grid.rows, execute: copyRow)
    } else {
      for row in 0..<grid.rows { copyRow(row) }
    }

    return ranges.map { range in
      let packetStart = outputScratch.advanced(by: range.start)
      appendHeader(
        to: packetStart, frame: frame, index: range.index, isLast: range.isLast,
        timestamp: captureTimeNanoseconds)
      let packet = Data(bytes: packetStart, count: range.end - range.start)
      return VideoFragment(
        frame: frame, index: range.index, isLast: range.isLast,
        captureTimeNanoseconds: range.index == 0 ? captureTimeNanoseconds : 0, packet: packet)
    }
  }

  private func appendHeader(
    to buffer: UnsafeMutableRawPointer,
    frame: UInt32,
    index: UInt16,
    isLast: Bool,
    timestamp: UInt64
  ) {
    storeBE(frame, at: buffer, offset: 0)
    storeBE(index, at: buffer, offset: 4)
    buffer.storeBytes(of: isLast ? 1 : 0, toByteOffset: 6, as: UInt8.self)
    storeBE(index == 0 ? timestamp : 0, at: buffer, offset: 7)
  }

  private func makeFragment(
    _ buffer: UnsafeMutableRawPointer,
    count: Int,
    frame: UInt32,
    index: UInt16,
    isLast: Bool,
    timestamp: UInt64
  ) -> VideoFragment {
    let data = Data(bytes: buffer, count: count)
    return VideoFragment(
      frame: frame, index: index, isLast: isLast,
      captureTimeNanoseconds: index == 0 ? timestamp : 0, packet: data)
  }
}

private func storeBE(_ value: UInt16, at buffer: UnsafeMutableRawPointer, offset: Int) {
  buffer.storeBytes(of: UInt8(value >> 8), toByteOffset: offset, as: UInt8.self)
  buffer.storeBytes(of: UInt8(value & 0xff), toByteOffset: offset + 1, as: UInt8.self)
}

private func storeBE(_ value: UInt32, at buffer: UnsafeMutableRawPointer, offset: Int) {
  buffer.storeBytes(of: UInt8((value >> 24) & 0xff), toByteOffset: offset, as: UInt8.self)
  buffer.storeBytes(of: UInt8((value >> 16) & 0xff), toByteOffset: offset + 1, as: UInt8.self)
  buffer.storeBytes(of: UInt8((value >> 8) & 0xff), toByteOffset: offset + 2, as: UInt8.self)
  buffer.storeBytes(of: UInt8(value & 0xff), toByteOffset: offset + 3, as: UInt8.self)
}

private func storeBE(_ value: UInt64, at buffer: UnsafeMutableRawPointer, offset: Int) {
  for index in 0..<8 {
    let shift = 56 - index * 8
    buffer.storeBytes(
      of: UInt8((value >> shift) & 0xff), toByteOffset: offset + index, as: UInt8.self)
  }
}
