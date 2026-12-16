import Foundation

/// Maps pixels to row-major tiles and stores candidate tiles in a compact bit set.
public struct TileGrid {
  /// Image width in pixels.
  public let width: Int
  /// Image height in pixels.
  public let height: Int
  /// Edge length of square tiles in pixels.
  public let tileSize: Int
  /// Number of tile columns.
  public let columns: Int
  /// Number of tile rows.
  public let rows: Int

  private var words: [UInt64]

  /// Creates a grid for an image and tile size.
  public init(width: Int, height: Int, tileSize: Int = 64) throws {
    guard width > 0, height > 0, tileSize > 0,
      width <= Int.max - tileSize + 1, height <= Int.max - tileSize + 1
    else {
      throw RemoteError.invalidRecord
    }
    self.width = width
    self.height = height
    self.tileSize = tileSize
    let columns = (width + tileSize - 1) / tileSize
    let rows = (height + tileSize - 1) / tileSize
    guard columns <= Int.max / rows else { throw RemoteError.invalidRecord }
    let tileCount = columns * rows
    guard tileCount <= Int.max - 63 else { throw RemoteError.invalidRecord }
    self.columns = columns
    self.rows = rows
    words = [UInt64](repeating: 0, count: (tileCount - 1) / 64 + 1)
  }

  /// Total number of tiles in row-major order.
  public var count: Int { columns * rows }

  /// Number of tiles currently marked as candidates.
  public var markedCount: Int {
    words.reduce(0) { $0 + $1.nonzeroBitCount }
  }

  /// Marks every tile as a candidate.
  public mutating func markAll() {
    words = [UInt64](repeating: .max, count: words.count)
    let remainder = count & 63
    if remainder != 0 {
      words[words.count - 1] = (UInt64(1) << remainder) - 1
    }
  }

  /// Marks all tiles intersecting the rectangles. Invalid or excessive input marks all tiles.
  public mutating func mark(_ rectangles: [CGRect]?, invalid: Bool = false) {
    guard let rectangles, !invalid, !rectangles.isEmpty, rectangles.count <= 4096 else {
      markAll()
      return
    }
    for rect in rectangles {
      let x = rect.origin.x
      let y = rect.origin.y
      let width = rect.size.width
      let height = rect.size.height
      let maxX = x + width
      let maxY = y + height
      guard x.isFinite, y.isFinite, width.isFinite, height.isFinite,
        width >= 0, height >= 0, maxX.isFinite, maxY.isFinite
      else {
        markAll()
        return
      }
      let minX = max(0, min(Double(self.width), x))
      let minY = max(0, min(Double(self.height), y))
      let endX = max(0, min(Double(self.width), maxX))
      let endY = max(0, min(Double(self.height), maxY))
      guard minX < endX, minY < endY else { continue }
      let firstColumn = Int(floor(minX)) / tileSize
      let firstRow = Int(floor(minY)) / tileSize
      let lastColumn = min(columns - 1, Int(ceil(endX) - 1) / tileSize)
      let lastRow = min(rows - 1, Int(ceil(endY) - 1) / tileSize)
      for row in firstRow...lastRow {
        for column in firstColumn...lastColumn {
          set(row * columns + column)
        }
      }
    }
  }

  /// Whether a row-major tile index is marked.
  public func contains(_ index: Int) -> Bool {
    guard index >= 0, index < count else { return false }
    return words[index >> 6] & (UInt64(1) << (index & 63)) != 0
  }

  /// Returns marked tile indices in ascending row-major order.
  public var indices: [Int] {
    var result: [Int] = []
    result.reserveCapacity(count)
    for wordIndex in words.indices {
      var word = words[wordIndex]
      while word != 0 {
        let bit = word.trailingZeroBitCount
        result.append(wordIndex * 64 + bit)
        word &= word - 1
      }
    }
    return result
  }

  /// Clears the candidate set while retaining its storage.
  public mutating func clear() {
    for index in words.indices {
      words[index] = 0
    }
  }

  private mutating func set(_ index: Int) {
    words[index >> 6] |= UInt64(1) << (index & 63)
  }
}
