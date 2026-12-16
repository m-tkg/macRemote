import Compression
import Darwin
import Dispatch
import Foundation

/// Writes decoded tiles directly into caller-owned display buffers.
public final class TileDecoder {
  /// Decoded image width in pixels.
  public let width: Int
  /// Decoded image height in pixels.
  public let height: Int
  /// Edge length of square tiles in pixels.
  public let tileSize: Int

  private let grid: TileGrid
  private let tileScratch: UnsafeMutablePointer<UInt8>
  private let tileScratchCapacity: Int
  private var generations: [UInt64]
  private var bufferGenerations: [Int: [UInt64]] = [:]
  private var pendingBufferID: Int?
  private var lastFrame: UInt32?
  private var pendingFrame: UInt32?
  private var nextFragment: UInt16 = 0

  private struct TileSlice {
    let index: Int
    let compression: TileCompression
    let offset: Int
    let payloadLength: Int
  }

  /// Creates a decoder for the announced 64-pixel-tile stream dimensions.
  public init(width: Int, height: Int, tileSize: Int = 64) throws {
    guard width > 0, height > 0, width <= 16384, height <= 16384, tileSize == 64 else {
      throw RemoteError.invalidRecord
    }
    let grid = try TileGrid(width: width, height: height, tileSize: tileSize)
    let maxTileBytes = min(tileSize, width) * min(tileSize, height) * 4
    guard maxTileBytes < Int.max, grid.rows <= Int.max / (maxTileBytes + 1) else {
      throw RemoteError.invalidRecord
    }
    guard maxTileBytes <= Int.max - 64 else { throw RemoteError.invalidRecord }
    let scratchCapacity = (maxTileBytes + 63) & ~63
    let scratchSize = scratchCapacity * grid.rows
    var scratch: UnsafeMutableRawPointer?
    guard posix_memalign(&scratch, 64, scratchSize) == 0, let scratch else {
      throw RemoteError.invalidRecord
    }
    self.width = width
    self.height = height
    self.tileSize = tileSize
    self.grid = grid
    tileScratch = scratch.bindMemory(to: UInt8.self, capacity: scratchSize)
    tileScratchCapacity = scratchCapacity
    generations = [UInt64](repeating: 0, count: grid.count)
  }

  deinit {
    free(UnsafeMutableRawPointer(tileScratch))
  }

  /// Returns tile indices a reused display buffer must copy from the newest buffer.
  public func tilesToSynchronize(bufferID: Int) -> [UInt32] {
    guard let previous = bufferGenerations[bufferID] else {
      return generations.indices.map(UInt32.init)
    }
    return generations.indices.filter { previous[$0] != generations[$0] }.map(UInt32.init)
  }

  /// Copies stale tile regions from the current display buffer into a reused buffer.
  public func synchronize(
    bufferID: Int,
    from source: UnsafeRawPointer,
    sourceBytesPerRow: Int,
    to target: UnsafeMutableRawPointer,
    targetBytesPerRow: Int
  ) throws {
    guard pendingFrame == nil, sourceBytesPerRow >= width * 4,
      targetBytesPerRow >= width * 4, height <= Int.max / sourceBytesPerRow,
      height <= Int.max / targetBytesPerRow
    else {
      throw RemoteError.invalidRecord
    }
    let stale = tilesToSynchronize(bufferID: bufferID)
    let copyTile: (Int) -> Void = { [self] staleIndex in
      let index = Int(stale[staleIndex])
      let column = index % grid.columns
      let tileRow = index / grid.columns
      let x = column * tileSize
      let y = tileRow * tileSize
      let tileWidth = min(tileSize, width - x)
      let tileHeight = min(tileSize, height - y)
      for row in 0..<tileHeight {
        let sourceOffset = (y + row) * sourceBytesPerRow + x * 4
        let targetOffset = (y + row) * targetBytesPerRow + x * 4
        memcpy(target.advanced(by: targetOffset), source.advanced(by: sourceOffset), tileWidth * 4)
      }
    }
    if stale.count >= 32 {
      DispatchQueue.concurrentPerform(iterations: stale.count, execute: copyTile)
    } else {
      for index in stale.indices { copyTile(index) }
    }
    bufferGenerations[bufferID] = generations
  }

  /// Validates and applies one fragment directly to a display buffer.
  public func apply(
    _ fragment: VideoFragment,
    to baseAddress: UnsafeMutableRawPointer,
    bytesPerRow: Int,
    bufferID: Int
  ) throws -> UInt32? {
    guard bytesPerRow >= width * 4, height <= Int.max / bytesPerRow,
      fragment.index == nextFragment,
      fragment.isLast || fragment.index < UInt16.max,
      pendingFrame == nil || pendingFrame == fragment.frame,
      lastFrame == nil || fragment.frame > lastFrame!
    else {
      throw RemoteError.invalidRecord
    }
    if let pendingBufferID, pendingBufferID != bufferID {
      throw RemoteError.invalidRecord
    }
    var slices: [TileSlice] = []
    return try fragment.withUnsafePacketBytes { packetBytes in
      guard let packetBase = packetBytes.baseAddress,
        let packetUInt8 = packetBytes.bindMemory(to: UInt8.self).baseAddress
      else {
        throw RemoteError.invalidRecord
      }
      try fragment.forEachTile(in: packetBytes) { tileIndex, compression, offset, length in
        let index = Int(tileIndex)
        guard index < grid.count, offset <= packetBytes.count,
          length <= packetBytes.count - offset
        else {
          throw RemoteError.invalidRecord
        }
        slices.append(
          TileSlice(
            index: index, compression: compression, offset: offset,
            payloadLength: length))
      }

      var indices = Set<Int>()
      var tilesByRow = Array(repeating: [TileSlice](), count: grid.rows)
      for slice in slices {
        guard indices.insert(slice.index).inserted else { throw RemoteError.invalidRecord }
        tilesByRow[slice.index / grid.columns].append(slice)
        let column = slice.index % grid.columns
        let tileX = column * tileSize
        let tileY = (slice.index / grid.columns) * tileSize
        let tileWidth = min(tileSize, width - tileX)
        let tileHeight = min(tileSize, height - tileY)
        let expectedBytes = tileWidth * tileHeight * 4
        if slice.compression == .none, slice.payloadLength != expectedBytes {
          throw RemoteError.invalidRecord
        }
      }

      let applied = UnsafeMutablePointer<UInt8>.allocate(capacity: grid.count)
      let failed = UnsafeMutablePointer<UInt8>.allocate(capacity: grid.count)
      applied.initialize(repeating: 0, count: grid.count)
      failed.initialize(repeating: 0, count: grid.count)
      defer {
        applied.deinitialize(count: grid.count)
        applied.deallocate()
        failed.deinitialize(count: grid.count)
        failed.deallocate()
      }

      let decodeRow: (Int) -> Void = { [self] tileRow in
        let rowScratch = tileScratch.advanced(by: tileRow * tileScratchCapacity)
        for slice in tilesByRow[tileRow] {
          let column = slice.index % grid.columns
          let tileX = column * tileSize
          let tileY = tileRow * tileSize
          let tileWidth = min(tileSize, width - tileX)
          let tileHeight = min(tileSize, height - tileY)
          let expectedBytes = tileWidth * tileHeight * 4
          let source: UnsafeRawPointer
          if slice.compression == .none {
            guard slice.payloadLength == expectedBytes else {
              failed[slice.index] = 1
              continue
            }
            source = UnsafeRawPointer(packetBase.advanced(by: slice.offset))
          } else {
            let decodedBytes = compression_decode_buffer(
              rowScratch, expectedBytes + 1,
              packetUInt8.advanced(by: slice.offset),
              slice.payloadLength, nil,
              COMPRESSION_LZ4)
            guard decodedBytes == expectedBytes else {
              failed[slice.index] = 1
              continue
            }
            source = UnsafeRawPointer(rowScratch)
          }
          for row in 0..<tileHeight {
            memcpy(
              baseAddress.advanced(by: (tileY + row) * bytesPerRow + tileX * 4),
              source.advanced(by: row * tileWidth * 4), tileWidth * 4)
          }
          applied[slice.index] = 1
        }
      }

      if slices.count >= 32 {
        DispatchQueue.concurrentPerform(iterations: grid.rows, execute: decodeRow)
      } else {
        for tileRow in 0..<grid.rows { decodeRow(tileRow) }
      }

      guard slices.allSatisfy({ failed[$0.index] == 0 && applied[$0.index] == 1 }) else {
        throw RemoteError.invalidRecord
      }
      var current = bufferGenerations[bufferID] ?? [UInt64](repeating: 0, count: grid.count)
      for slice in slices {
        generations[slice.index] &+= 1
        current[slice.index] = generations[slice.index]
      }
      bufferGenerations[bufferID] = current

      if !fragment.isLast {
        nextFragment = fragment.index + 1
      }
      pendingFrame = fragment.frame
      pendingBufferID = bufferID
      guard fragment.isLast else { return nil }
      lastFrame = fragment.frame
      pendingFrame = nil
      pendingBufferID = nil
      nextFragment = 0
      return fragment.frame
    }
  }
}
