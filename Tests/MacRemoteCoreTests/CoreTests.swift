import Compression
import CryptoKit
import Darwin
import XCTest

@testable import MacRemoteCore

class MemoryStoreTestCase: XCTestCase {
  override func setUp() {
    super.setUp()
    KeychainAccessAudit.reset()
    IdentityStoreProvider.installTestStore(MemoryIdentityStore.shared)
    XCTAssertTrue(IdentityStoreProvider.current is MemoryIdentityStore)
  }

  override func tearDown() {
    XCTAssertEqual(KeychainAccessAudit.attemptedCalls, 0)
    super.tearDown()
  }
}

final class CoreTests: MemoryStoreTestCase {

  func testDisplayRequestAndNoticeRoundTrip() throws {
    let request = try DisplayRequest(width: 3024, height: 1964, scale: 2, refreshRate: 60)
    XCTAssertEqual(
      try ControlMessage.decode(ControlMessage.displayRequest(request).encoded),
      .displayRequest(request))
    XCTAssertEqual(
      try ControlMessage.decode(ControlMessage.notice("fallback理由").encoded),
      .notice("fallback理由"))
    let longNotice = String(repeating: "é", count: 600)
    guard
      case .notice(let boundedNotice) = try ControlMessage.decode(
        ControlMessage.notice(longNotice).encoded)
    else { return XCTFail("notice did not decode") }
    XCTAssertLessThanOrEqual(boundedNotice.utf8.count, 1024)
    XCTAssertThrowsError(try ControlMessage.decode(Data([13] + Array(repeating: 65, count: 1025))))
  }

  func testDisplayRequestRejectsOutOfRangeValues() {
    XCTAssertThrowsError(try DisplayRequest(width: 0, height: 1, scale: 1, refreshRate: 60))
    XCTAssertThrowsError(try DisplayRequest(width: 16385, height: 1, scale: 1, refreshRate: 60))
    XCTAssertThrowsError(try DisplayRequest(width: 1, height: 16385, scale: 1, refreshRate: 60))
    XCTAssertThrowsError(try DisplayRequest(width: 1, height: 1, scale: 3, refreshRate: 60))
    XCTAssertThrowsError(try DisplayRequest(width: 1, height: 1, scale: 1, refreshRate: 0))
    XCTAssertThrowsError(try DisplayRequest(width: 1, height: 1, scale: 1, refreshRate: 241))
    XCTAssertThrowsError(try DisplayRequest(width: 1, height: 2, scale: 2, refreshRate: 60))
    XCTAssertThrowsError(try DisplayRequest(width: 4, height: 3, scale: 2, refreshRate: 60))
  }

  func testTestHostDetectionUsesOnlyXCTestEnvironment() {
    XCTAssertFalse(IdentityStoreProvider.isTestHost(environment: [:]))
    XCTAssertTrue(
      IdentityStoreProvider.isTestHost(
        environment: ["XCTestConfigurationFilePath": "/tmp/test.xctest"]))
    XCTAssertTrue(
      IdentityStoreProvider.isTestHost(environment: ["XCTestBundlePath": "/tmp/test.xctest"]))
  }

  func testDisplayListAndSelectionControlRoundTrip() throws {
    let displays = try DisplayList(
      displays: [
        DisplayDescriptor(
          id: 17, pixelWidth: 3024, pixelHeight: 1964, isMain: true, name: "Main Display"),
        DisplayDescriptor(
          id: 29, pixelWidth: 1920, pixelHeight: 1080, isMain: false, name: "外部画面"),
      ])
    XCTAssertEqual(
      try ControlMessage.decode(ControlMessage.displayList(displays).encoded),
      .displayList(displays))
    XCTAssertEqual(
      try ControlMessage.decode(
        ControlMessage.selectDisplay(.physical(displayID: 29)).encoded),
      .selectDisplay(.physical(displayID: 29)))
    XCTAssertEqual(
      try ControlMessage.decode(ControlMessage.selectDisplay(.virtual).encoded),
      .selectDisplay(.virtual))
  }

  func testDisplayListRejectsInvalidCountsNamesAndFields() throws {
    let display = try DisplayDescriptor(
      id: 1, pixelWidth: 1920, pixelHeight: 1080, isMain: true, name: "Built-in")
    XCTAssertThrowsError(
      try DisplayDescriptor(
        id: 0, pixelWidth: 1920, pixelHeight: 1080, isMain: true, name: "Built-in"))
    XCTAssertThrowsError(
      try DisplayDescriptor(
        id: 1, pixelWidth: 0, pixelHeight: 1080, isMain: true, name: "Built-in"))
    XCTAssertThrowsError(
      try DisplayDescriptor(
        id: 1, pixelWidth: 1920, pixelHeight: 1080, isMain: true,
        name: String(repeating: "x", count: 65)))
    XCTAssertThrowsError(try DisplayList(displays: []))
    XCTAssertThrowsError(try DisplayList(displays: [display, display]))
    let tooMany = try (1...17).map {
      try DisplayDescriptor(
        id: UInt32($0), pixelWidth: 1920, pixelHeight: 1080,
        isMain: $0 == 1, name: "Screen \($0)")
    }
    XCTAssertThrowsError(try DisplayList(displays: tooMany))
    XCTAssertThrowsError(try ControlMessage.decode(Data([14, 1, 0])))
    XCTAssertThrowsError(try ControlMessage.decode(Data([15, 0, 0, 0, 0, 0])))
    XCTAssertThrowsError(try ControlMessage.decode(Data([15, 1, 0, 0, 0, 1])))
  }

  func testDisplaySelectionResolverUsesMainRestoresPreferenceAndFallsBack() throws {
    let list = try DisplayList(
      displays: [
        DisplayDescriptor(
          id: 10, pixelWidth: 3024, pixelHeight: 1964, isMain: true, name: "Built-in"),
        DisplayDescriptor(
          id: 20, pixelWidth: 1920, pixelHeight: 1080, isMain: false, name: "Office"),
      ])
    XCTAssertEqual(
      DisplaySelectionResolver.initial(from: list, previous: nil), .physical(displayID: 10))
    XCTAssertEqual(
      DisplaySelectionResolver.initial(
        from: list, previous: .physical(name: "Office", pixelWidth: 1920, pixelHeight: 1080)),
      .physical(displayID: 20))
    XCTAssertEqual(
      DisplaySelectionResolver.initial(from: list, previous: .virtual), .virtual)
    XCTAssertEqual(
      DisplaySelectionResolver.valid(.physical(displayID: 99), in: list), .physical(displayID: 10))
  }

  func testDisplaySelectionStateKeepsLatestChoiceAndFallsBackWhenRemoved() throws {
    let screens = try DisplayList(
      displays: [
        DisplayDescriptor(
          id: 10, pixelWidth: 3024, pixelHeight: 1964, isMain: true, name: "Built-in"),
        DisplayDescriptor(
          id: 20, pixelWidth: 1920, pixelHeight: 1080, isMain: false, name: "Office"),
      ])
    var state = DisplaySelectionState()
    let first = state.choose(.virtual, from: screens)
    let revision = state.revision
    let latest = state.choose(.physical(displayID: 20), from: screens)
    XCTAssertEqual(first, .virtual)
    XCTAssertEqual(latest, .physical(displayID: 20))
    XCTAssertFalse(state.accepts(revision: revision))
    XCTAssertFalse(state.requiresVirtualDisplay)

    let remaining = try DisplayList(displays: [screens.displays[0]])
    XCTAssertEqual(state.updateDisplays(remaining), .physical(displayID: 10))
    XCTAssertEqual(state.selection, .physical(displayID: 10))
  }

  func testDisplaySelectionStateTracksVirtualPhysicalTransitions() throws {
    let screens = try DisplayList(
      displays: [
        DisplayDescriptor(
          id: 10, pixelWidth: 3024, pixelHeight: 1964, isMain: true, name: "Built-in")
      ])
    var state = DisplaySelectionState(selection: .physical(displayID: 10))
    XCTAssertFalse(state.requiresVirtualDisplay)
    let toVirtual = state.transition(to: .virtual, in: screens)
    XCTAssertTrue(toVirtual.createsVirtualDisplay)
    XCTAssertFalse(toVirtual.destroysVirtualDisplay)
    _ = state.choose(.virtual, from: screens)
    XCTAssertTrue(state.requiresVirtualDisplay)
    let toPhysical = state.transition(to: .physical(displayID: 10), in: screens)
    XCTAssertFalse(toPhysical.createsVirtualDisplay)
    XCTAssertTrue(toPhysical.destroysVirtualDisplay)
    _ = state.choose(.physical(displayID: 10), from: screens)
    XCTAssertFalse(state.requiresVirtualDisplay)
  }

  func testVideoStreamControlAndFragmentRoundTrip() throws {
    let start = try StreamStart(width: 129, height: 65, compression: .lz4)
    XCTAssertEqual(
      try ControlMessage.decode(ControlMessage.streamStart(start).encoded), .streamStart(start))
    XCTAssertEqual(try ControlMessage.decode(ControlMessage.frameAck(42).encoded), .frameAck(42))
    let f = VideoFragment(
      frame: 9, index: 0, isLast: true, captureTimeNanoseconds: 123,
      tiles: [TileRecord(index: 2, compression: .none, bytes: Data([1, 2, 3]))])
    XCTAssertEqual(try VideoFragment.decode(f.encoded), f)
    XCTAssertEqual(f.tileCount, 1)
    XCTAssertThrowsError(try VideoFragment.decode(Data(f.encoded.dropLast())))
  }

  func testMalformedVideoFragmentTailsAreRejectedBeforeReadingHeader() throws {
    let header = VideoFragment(
      frame: 1, index: 0, isLast: true, captureTimeNanoseconds: 0, tiles: []
    ).encoded
    for tailLength in 1...8 {
      XCTAssertThrowsError(
        try VideoFragment.decode(header + Data(repeating: 0, count: tailLength)))
    }
  }

  func testVideoFragmentRejectsRecordPayloadOverCipherLimit() throws {
    let fragment = VideoFragment(
      frame: 1, index: 0, isLast: true, captureTimeNanoseconds: 0, tiles: []
    ).encoded
    XCTAssertThrowsError(try VideoFragment.decode(Data(repeating: 0, count: 4 * 1024 * 1024)))
    XCTAssertLessThanOrEqual(fragment.count, 4 * 1024 * 1024 - 1)
  }

  func testLZ4DecoderRejectsExpandedTileLargerThanEdgeTile() throws {
    let raw = Data(repeating: 7, count: 64 * 64 * 4)
    var encoded = [UInt8](repeating: 0, count: raw.count)
    let encodedCount = raw.withUnsafeBytes { source in
      compression_encode_buffer(
        &encoded, encoded.count, source.bindMemory(to: UInt8.self).baseAddress!, raw.count,
        nil, COMPRESSION_LZ4)
    }
    XCTAssertGreaterThan(encodedCount, 0)
    let decoder = try TileDecoder(width: 32, height: 32)
    var output = [UInt8](repeating: 0, count: 32 * 32 * 4)
    let fragment = VideoFragment(
      frame: 1, index: 0, isLast: true, captureTimeNanoseconds: 0,
      tiles: [TileRecord(index: 0, compression: .lz4, bytes: Data(encoded.prefix(encodedCount)))])
    XCTAssertThrowsError(
      try output.withUnsafeMutableBytes {
        try decoder.apply(fragment, to: $0.baseAddress!, bytesPerRow: 128, bufferID: 0)
      })
    let valid = VideoFragment(
      frame: 1, index: 0, isLast: true, captureTimeNanoseconds: 0,
      tiles: [
        TileRecord(index: 0, compression: .none, bytes: Data(repeating: 3, count: 32 * 32 * 4))
      ])
    let completed = try output.withUnsafeMutableBytes {
      try decoder.apply(valid, to: $0.baseAddress!, bytesPerRow: 128, bufferID: 0)
    }
    XCTAssertEqual(completed, 1)
    XCTAssertEqual(output.first, 3)
  }

  func testDecoderRejectsFragmentIndexWrapBeforeMutation() throws {
    let decoder = try TileDecoder(width: 1, height: 1)
    var output = [UInt8](repeating: 0, count: 4)
    for index in 0..<UInt16.max {
      let fragment = VideoFragment(
        frame: 1, index: index, isLast: false, captureTimeNanoseconds: 0, tiles: [])
      _ = try output.withUnsafeMutableBytes {
        try decoder.apply(fragment, to: $0.baseAddress!, bytesPerRow: 4, bufferID: 0)
      }
    }
    let wrapped = VideoFragment(
      frame: 1, index: UInt16.max, isLast: false, captureTimeNanoseconds: 0, tiles: [])
    XCTAssertThrowsError(
      try output.withUnsafeMutableBytes {
        try decoder.apply(wrapped, to: $0.baseAddress!, bytesPerRow: 4, bufferID: 0)
      })
  }

  func testDecoderRejectsSynchronizeDuringIncompleteFrame() throws {
    let decoder = try TileDecoder(width: 64, height: 64)
    let fragment = VideoFragment(
      frame: 1, index: 0, isLast: false, captureTimeNanoseconds: 0,
      tiles: [
        TileRecord(index: 0, compression: .none, bytes: Data(repeating: 5, count: 64 * 64 * 4))
      ])
    var first = [UInt8](repeating: 0, count: 64 * 64 * 4)
    var second = first
    _ = try first.withUnsafeMutableBytes {
      try decoder.apply(fragment, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
    }
    XCTAssertThrowsError(
      try first.withUnsafeBytes { source in
        try second.withUnsafeMutableBytes { target in
          try decoder.synchronize(
            bufferID: 1, from: source.baseAddress!, sourceBytesPerRow: 256,
            to: target.baseAddress!, targetBytesPerRow: 256)
        }
      })
  }

  func testUnchangedFrameDoesNotConsumeAckWindow() throws {
    let width = 64
    let rowBytes = width * 4
    let source = [UInt8](repeating: 0, count: rowBytes * 64)
    let encoder = try TileEncoder(width: width, height: 64, bytesPerRow: rowBytes)
    _ = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 1,
        nowNanoseconds: 2_000_000_000)
    }
    let unchanged = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 2, captureTimeNanoseconds: 2,
        nowNanoseconds: 2_000_000_001)
    }
    XCTAssertTrue(unchanged.isEmpty)
    var flow = FrameFlowController<Int>(maximumInFlight: 1)
    XCTAssertEqual(flow.offer(1, number: 1, now: 10), 1)
    XCTAssertNil(flow.offer(2, number: 2, now: 20))
    XCTAssertEqual(flow.cancelUnsent(1)?.frame, 2)
    XCTAssertEqual(flow.acknowledge(2)?.sentAt, 20)
  }

  func testFrameFlowNormalizesEmptyDirtyRectsAndReturnsThemWithAck() {
    var flow = FrameFlowController<Int>(maximumInFlight: 1)
    XCTAssertEqual(flow.offer(1, number: 1, now: 10), 1)
    XCTAssertNil(flow.offer(2, number: 2, now: 20, dirtyRects: []))
    XCTAssertNil(
      flow.offer(3, number: 3, now: 30, dirtyRects: [CGRect(x: 1, y: 1, width: 1, height: 1)]))
    let released = flow.acknowledge(1)
    XCTAssertEqual(released?.pendingFrame?.frame, 3)
    XCTAssertNil(released?.pendingFrame?.dirtyRects)
    XCTAssertNil(flow.acknowledge(1))
    XCTAssertNil(flow.offer(4, number: 3, now: 40))
  }

  func testFrameFlowNormalizesExcessiveDirtyRectanglesToFullScan() {
    var flow = FrameFlowController<Int>(maximumInFlight: 1)
    XCTAssertEqual(flow.offer(1, number: 1, now: 10), 1)
    XCTAssertNil(
      flow.offer(2, number: 2, now: 20, dirtyRects: [CGRect](repeating: .zero, count: 4097)))
    let acknowledged = flow.acknowledge(1)
    XCTAssertNil(acknowledged?.pendingFrame?.dirtyRects)
  }

  func testRawEncoderSplitsFullFrameIntoBoundedFragments() throws {
    let width = 3024
    let height = 1964
    let rowBytes = width * 4
    let pixels = [UInt8](repeating: 0x7f, count: rowBytes * height)
    let encoder = try TileEncoder(width: width, height: height, bytesPerRow: rowBytes)
    let fragments = try pixels.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 1,
        nowNanoseconds: 2_000_000_000)
    }
    XCTAssertEqual(fragments.count, 6)
    XCTAssertTrue(fragments.allSatisfy { $0.encoded.count <= 4 * 1024 * 1024 - 1 })
    XCTAssertTrue(fragments.dropLast().allSatisfy { !$0.isLast })
    XCTAssertTrue(fragments.last?.isLast == true)
    let key = Data(repeating: 9, count: 32)
    let cipher = RecordCipher(sendKey: key, receiveKey: key)
    for fragment in fragments {
      let sealed = try cipher.seal(channel: .video, payload: fragment.encoded)
      let (channel, payload) = try cipher.open(sealed)
      XCTAssertEqual(channel, .video)
      XCTAssertEqual(try VideoFragment.decode(payload), fragment)
    }
  }

  func testVideoDecoderRejectsFragmentSequenceAndTileBounds() throws {
    let decoder = try TileDecoder(width: 64, height: 64)
    var buffer = [UInt8](repeating: 0, count: 64 * 64 * 4)
    let skipped = VideoFragment(
      frame: 1, index: 1, isLast: true, captureTimeNanoseconds: 0, tiles: [])
    XCTAssertThrowsError(
      try buffer.withUnsafeMutableBytes {
        try decoder.apply(skipped, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
      })
    let outOfRange = VideoFragment(
      frame: 1, index: 0, isLast: true, captureTimeNanoseconds: 0,
      tiles: [
        TileRecord(index: 1, compression: .none, bytes: Data(repeating: 0, count: 64 * 64 * 4))
      ])
    XCTAssertThrowsError(
      try buffer.withUnsafeMutableBytes {
        try decoder.apply(outOfRange, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
      })
    let wrongLength = VideoFragment(
      frame: 1, index: 0, isLast: true, captureTimeNanoseconds: 0,
      tiles: [TileRecord(index: 0, compression: .none, bytes: Data([0]))])
    XCTAssertThrowsError(
      try buffer.withUnsafeMutableBytes {
        try decoder.apply(wrongLength, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
      })
  }

  func testVideoDecoderRejectsDuplicateAndBackwardFrameNumbers() throws {
    let decoder = try TileDecoder(width: 64, height: 64)
    var buffer = [UInt8](repeating: 0, count: 64 * 64 * 4)
    let frame = VideoFragment(
      frame: 2, index: 0, isLast: true, captureTimeNanoseconds: 0,
      tiles: [
        TileRecord(index: 0, compression: .none, bytes: Data(repeating: 1, count: buffer.count))
      ])
    _ = try buffer.withUnsafeMutableBytes {
      try decoder.apply(frame, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
    }
    for number in [UInt32(2), 1] {
      let stale = VideoFragment(
        frame: number, index: 0, isLast: true, captureTimeNanoseconds: 0, tiles: [])
      XCTAssertThrowsError(
        try buffer.withUnsafeMutableBytes {
          try decoder.apply(stale, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
        })
    }
  }

  func testVideoDecoderRejectsDuplicateTilesAndCorruptLZ4() throws {
    let decoder = try TileDecoder(width: 64, height: 64)
    var buffer = [UInt8](repeating: 0, count: 64 * 64 * 4)
    let duplicate = VideoFragment(
      frame: 1, index: 0, isLast: true, captureTimeNanoseconds: 0,
      tiles: [
        TileRecord(index: 0, compression: .none, bytes: Data(repeating: 1, count: buffer.count)),
        TileRecord(index: 0, compression: .none, bytes: Data(repeating: 2, count: buffer.count)),
      ])
    XCTAssertThrowsError(
      try buffer.withUnsafeMutableBytes {
        try decoder.apply(duplicate, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
      })
    let corrupt = VideoFragment(
      frame: 1, index: 0, isLast: true, captureTimeNanoseconds: 0,
      tiles: [TileRecord(index: 0, compression: .lz4, bytes: Data([0]))])
    XCTAssertThrowsError(
      try buffer.withUnsafeMutableBytes {
        try decoder.apply(corrupt, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
      })
  }

  func testVideoDecoderRejectsChangedFrameAndBufferDuringFragments() throws {
    let first = VideoFragment(
      frame: 1, index: 0, isLast: false, captureTimeNanoseconds: 0, tiles: [])
    let changedFrame = VideoFragment(
      frame: 2, index: 1, isLast: true, captureTimeNanoseconds: 0, tiles: [])
    let changedBuffer = VideoFragment(
      frame: 1, index: 1, isLast: true, captureTimeNanoseconds: 0, tiles: [])
    let frameDecoder = try TileDecoder(width: 64, height: 64)
    var firstBuffer = [UInt8](repeating: 0, count: 64 * 64 * 4)
    _ = try firstBuffer.withUnsafeMutableBytes {
      try frameDecoder.apply(first, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
    }
    XCTAssertThrowsError(
      try firstBuffer.withUnsafeMutableBytes {
        try frameDecoder.apply(changedFrame, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
      })
    let bufferDecoder = try TileDecoder(width: 64, height: 64)
    var secondBuffer = firstBuffer
    _ = try firstBuffer.withUnsafeMutableBytes {
      try bufferDecoder.apply(first, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 0)
    }
    XCTAssertThrowsError(
      try secondBuffer.withUnsafeMutableBytes {
        try bufferDecoder.apply(changedBuffer, to: $0.baseAddress!, bytesPerRow: 256, bufferID: 1)
      })
  }

  func testTileGridMarksDirtyRectanglesAndFallsBackToFullImage() throws {
    var grid = try TileGrid(width: 129, height: 65)
    grid.mark([CGRect(x: 64, y: 0, width: 1, height: 1)])
    XCTAssertEqual(grid.indices, [1])
    grid.clear()
    grid.mark([], invalid: true)
    XCTAssertEqual(grid.markedCount, grid.count)
    grid.clear()
    grid.mark(nil)
    XCTAssertEqual(grid.markedCount, grid.count)
    XCTAssertThrowsError(try TileGrid(width: Int.max, height: 64))
  }

  func testEncoderUsesPeriodicFullScanAndSendsOnlyActuallyChangedTiles() throws {
    let width = 128
    let rowBytes = width * 4
    var source = [UInt8](repeating: 0, count: rowBytes * 64)
    let encoder = try TileEncoder(width: width, height: 64, bytesPerRow: rowBytes)
    _ = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 1,
        nowNanoseconds: 2_000_000_000)
    }
    source[65 * 4] = 81
    let beforeScan = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 2, captureTimeNanoseconds: 2,
        nowNanoseconds: 2_500_000_000)
    }
    XCTAssertTrue(beforeScan.isEmpty)
    let scanned = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 3, captureTimeNanoseconds: 3,
        nowNanoseconds: 3_000_000_000)
    }
    XCTAssertEqual(scanned.flatMap(\.tiles).map(\.index), [1])
    source[0] = 99
    encoder.accumulateDirtyRects([CGRect(x: 0, y: 0, width: 128, height: 64)])
    let minimal = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 4, captureTimeNanoseconds: 4,
        nowNanoseconds: 3_000_000_001)
    }
    XCTAssertEqual(minimal.flatMap(\.tiles).map(\.index), [0])
  }

  func testDroppedCapturesAccumulateDirtyTileCandidates() throws {
    let width = 128
    let height = 64
    let rowBytes = width * 4
    var source = [UInt8](repeating: 0, count: rowBytes * height)
    let encoder = try TileEncoder(width: width, height: height, bytesPerRow: rowBytes)
    let decoder = try TileDecoder(width: width, height: height)
    var output = [UInt8](repeating: 0, count: source.count)

    let initial = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 1,
        nowNanoseconds: 2_000_000_000)
    }
    for fragment in initial {
      _ = try output.withUnsafeMutableBytes {
        try decoder.apply(fragment, to: $0.baseAddress!, bytesPerRow: rowBytes, bufferID: 0)
      }
    }

    source[0] = 41
    encoder.dropFrame(dirtyRects: [CGRect(x: 0, y: 0, width: 1, height: 1)])
    source[65 * 4] = 82
    encoder.dropFrame(dirtyRects: [CGRect(x: 65, y: 0, width: 1, height: 1)])
    let latest = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 2, captureTimeNanoseconds: 2,
        nowNanoseconds: 2_000_000_001)
    }
    XCTAssertEqual(latest.flatMap(\.tiles).map(\.index), [0, 1])
    for fragment in latest {
      _ = try output.withUnsafeMutableBytes {
        try decoder.apply(fragment, to: $0.baseAddress!, bytesPerRow: rowBytes, bufferID: 0)
      }
    }
    XCTAssertEqual(output, source)
  }

  func testTileEncoderDecoderHandlesPaddedStrideAndEdgeTiles() throws {
    let width = 67
    let height = 65
    let stride = width * 4 + 20
    var source = [UInt8](repeating: 0xee, count: stride * height)
    for y in 0..<height {
      for x in 0..<width {
        let o = y * stride + x * 4
        source[o] = UInt8(x)
        source[o + 1] = UInt8(y)
        source[o + 2] = UInt8(x ^ y)
        source[o + 3] = 255
      }
    }
    for compression in [TileCompression.none, .lz4] {
      let encoder = try TileEncoder(width: width, height: height, bytesPerRow: stride)
      let fragments = try source.withUnsafeBytes {
        try encoder.encode(
          baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 55,
          compression: compression, nowNanoseconds: 2_000_000_000)
      }
      XCTAssertEqual(fragments.count, 1)
      var output = [UInt8](repeating: 0, count: stride * height)
      let decoder = try TileDecoder(width: width, height: height)
      for fragment in fragments {
        let done = try output.withUnsafeMutableBytes {
          try decoder.apply(fragment, to: $0.baseAddress!, bytesPerRow: stride, bufferID: 0)
        }
        XCTAssertEqual(done, 1)
      }
      for y in 0..<height {
        XCTAssertEqual(
          Array(output[y * stride..<y * stride + width * 4]),
          Array(source[y * stride..<y * stride + width * 4]))
      }
    }
  }

  func test3024ImagesRoundTripForAllPatternsAndCompressionModes() throws {
    let width = 3024
    let height = 1964
    let rowBytes = width * 4
    for pattern in 0..<5 {
      var source = [UInt8](repeating: 0, count: rowBytes * height)
      var random: UInt32 = 0x1234_5678
      for y in 0..<height {
        for x in 0..<width {
          let offset = y * rowBytes + x * 4
          switch pattern {
          case 0:
            source[offset] = UInt8(x & 255)
            source[offset + 1] = UInt8(y & 255)
            source[offset + 2] = UInt8((x + y) & 255)
          case 1:
            let value: UInt8 = ((x ^ y) & 1) == 0 ? 255 : 0
            source[offset] = value
            source[offset + 1] = value
            source[offset + 2] = value
          case 2:
            source[offset] = 91
            source[offset + 1] = 91
            source[offset + 2] = 91
          case 3:
            let cellX = x % 24
            let cellY = y % 40
            let stroke =
              (cellX == 3 || cellX == 4) && cellY > 4 && cellY < 34
              || (cellY == 5 || cellY == 20 || cellY == 33) && cellX > 3 && cellX < 21
              || (cellX == 20 || cellX == 19) && cellY > 5 && cellY < 33
            let value: UInt8 = stroke ? 240 : 12
            source[offset] = value
            source[offset + 1] = value
            source[offset + 2] = value
          default:
            random = random &* 1_664_525 &+ 1_013_904_223
            source[offset] = UInt8(truncatingIfNeeded: random >> 24)
            random = random &* 1_664_525 &+ 1_013_904_223
            source[offset + 1] = UInt8(truncatingIfNeeded: random >> 24)
            random = random &* 1_664_525 &+ 1_013_904_223
            source[offset + 2] = UInt8(truncatingIfNeeded: random >> 24)
          }
          source[offset + 3] = 255
        }
      }
      for compression in [TileCompression.none, .lz4] {
        let encoder = try TileEncoder(width: width, height: height, bytesPerRow: rowBytes)
        let decoder = try TileDecoder(width: width, height: height)
        var output = [UInt8](repeating: 0, count: source.count)
        let fragments = try source.withUnsafeBytes {
          try encoder.encode(
            baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 1,
            compression: compression, nowNanoseconds: 2_000_000_000)
        }
        for fragment in fragments {
          _ = try output.withUnsafeMutableBytes {
            try decoder.apply(
              fragment, to: $0.baseAddress!, bytesPerRow: rowBytes, bufferID: 0)
          }
        }
        XCTAssertEqual(output, source, "pattern \(pattern), compression \(compression)")
        if compression == .lz4 && [0, 3, 4].contains(pattern) {
          let encodedBytes = fragments.flatMap(\.tiles).reduce(0) { $0 + $1.bytes.count }
          let ratio = Double(encodedBytes) / Double(source.count)
          print("VIDEO_RATIO pattern=\(pattern) lz4_ratio=\(ratio)")
        }
      }
    }
  }

  func testThreeDisplayBuffersStaySynchronizedAcrossFrames() throws {
    let width = 129
    let height = 97
    let rowBytes = width * 4
    let encoder = try TileEncoder(width: width, height: height, bytesPerRow: rowBytes)
    let decoder = try TileDecoder(width: width, height: height)
    var source = [UInt8](repeating: 20, count: rowBytes * height)
    var buffers = (0..<3).map { _ in [UInt8](repeating: 0, count: rowBytes * height) }

    func sendFrame(_ frame: UInt32, bufferID: Int) throws {
      let fragments = try source.withUnsafeBytes {
        try encoder.encode(
          baseAddress: $0.baseAddress!, frame: frame, captureTimeNanoseconds: UInt64(frame),
          nowNanoseconds: 2_000_000_000 + UInt64(frame))
      }
      for fragment in fragments {
        _ = try buffers[bufferID].withUnsafeMutableBytes {
          try decoder.apply(
            fragment, to: $0.baseAddress!, bytesPerRow: rowBytes, bufferID: bufferID)
        }
      }
    }

    func synchronizeBuffer(_ targetID: Int, from sourceID: Int) throws {
      let sourcePixels = buffers[sourceID]
      try sourcePixels.withUnsafeBytes { sourceBuffer in
        try buffers[targetID].withUnsafeMutableBytes { target in
          try decoder.synchronize(
            bufferID: targetID, from: sourceBuffer.baseAddress!, sourceBytesPerRow: rowBytes,
            to: target.baseAddress!, targetBytesPerRow: rowBytes)
        }
      }
    }

    try sendFrame(1, bufferID: 0)
    source[0] = 33
    encoder.accumulateDirtyRects([CGRect(x: 0, y: 0, width: 1, height: 1)])
    try synchronizeBuffer(1, from: 0)
    try sendFrame(2, bufferID: 1)
    XCTAssertEqual(decoder.tilesToSynchronize(bufferID: 0), [0])
    source[rowBytes * 66 + 66 * 4] = 44
    encoder.accumulateDirtyRects([CGRect(x: 66, y: 66, width: 1, height: 1)])
    try synchronizeBuffer(2, from: 1)
    try sendFrame(3, bufferID: 2)

    for bufferID in 0..<3 {
      let sourceID = (bufferID + 2) % 3
      try synchronizeBuffer(bufferID, from: sourceID)
      XCTAssertEqual(buffers[bufferID], source)
    }
  }

  func testLZ4EncoderFallsBackToRawTilesForRandomPixels() throws {
    var source = [UInt8](repeating: 0, count: 64 * 64 * 4)
    var state: UInt32 = 0x1234_5678
    for index in source.indices {
      state = state &* 1_664_525 &+ 1_013_904_223
      source[index] = UInt8(truncatingIfNeeded: state >> 24)
    }
    let encoder = try TileEncoder(width: 64, height: 64, bytesPerRow: 256)
    let fragments = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 0,
        compression: .lz4, nowNanoseconds: 2_000_000_000)
    }
    XCTAssertEqual(fragments.flatMap(\.tiles).map(\.compression), [.none])
  }

  func testFlowControllerRetainsOnlyLatestPendingFrame() {
    var flow = FrameFlowController<Int>(maximumInFlight: 2)
    XCTAssertEqual(flow.offer(10, number: 1, now: 100), 10)
    XCTAssertEqual(flow.offer(20, number: 2, now: 200), 20)
    XCTAssertNil(
      flow.offer(30, number: 3, now: 300, dirtyRects: [CGRect(x: 0, y: 0, width: 1, height: 1)]))
    XCTAssertNil(
      flow.offer(40, number: 4, now: 400, dirtyRects: [CGRect(x: 64, y: 0, width: 1, height: 1)]))
    let acknowledgement = flow.acknowledge(1)
    XCTAssertEqual(acknowledgement?.pendingFrame?.frame, 40)
    XCTAssertEqual(flow.inFlight.count, 2)
    XCTAssertEqual(flow.inFlight[4], 400)
    XCTAssertEqual(acknowledgement?.pendingFrame?.dirtyRects?.count, 2)
  }

  func testLZ4TileRoundTripDirtyAccumulationAndStatistics() throws {
    let width = 128
    let height = 128
    let stride = width * 4
    var source = [UInt8](repeating: 0, count: stride * height)
    for y in 0..<height {
      for x in 0..<width {
        let o = y * stride + x * 4
        source[o] = UInt8((x + y) % 7)
        source[o + 1] = UInt8((x + y) % 7)
        source[o + 2] = UInt8((x + y) % 7)
        source[o + 3] = 255
      }
    }
    let encoder = try TileEncoder(width: width, height: height, bytesPerRow: stride)
    encoder.accumulateDirtyRects(nil)
    let start = DispatchTime.now().uptimeNanoseconds
    let fragments = try source.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 1, compression: .lz4,
        nowNanoseconds: 2_000_000_000)
    }
    XCTAssertTrue(fragments.flatMap(\.tiles).contains { $0.compression == .lz4 })
    var output = [UInt8](repeating: 0, count: stride * height)
    let decoder = try TileDecoder(width: width, height: height)
    for f in fragments {
      _ = try output.withUnsafeMutableBytes {
        try decoder.apply(f, to: $0.baseAddress!, bytesPerRow: stride, bufferID: 1)
      }
    }
    XCTAssertEqual(output, source)
    source[64 * 4] = 71
    encoder.dropFrame(dirtyRects: [CGRect(x: 64, y: 0, width: 1, height: 1)])
    XCTAssertEqual(
      try source.withUnsafeBytes {
        try encoder.encode(
          baseAddress: $0.baseAddress!, frame: 2, captureTimeNanoseconds: 2,
          nowNanoseconds: 2_000_000_001
        ).flatMap(\.tiles).map(\.index)
      }, [1])
    var stats = VideoStatistics()
    XCTAssertNil(
      stats.add(
        .init(tiles: 4, bytes: 100, encodeNanoseconds: 10, captureToAckNanoseconds: 30), now: start)
    )
    XCTAssertEqual(
      stats.add(
        .init(tiles: 2, bytes: 50, encodeNanoseconds: 20, captureToAckNanoseconds: 40),
        now: start + 5_000_000_000)?.p95Latency, 40)
    XCTAssertNil(
      stats.add(
        .init(tiles: 1, bytes: 25, encodeNanoseconds: 5, captureToAckNanoseconds: 10),
        now: start))
  }

  func testVideoPerformanceMeasurementAt3024x1964() throws {
    let width = 3024
    let height = 1964
    let rowBytes = width * 4
    let initial = [UInt8](repeating: 0, count: rowBytes * height)
    for mode in [TileCompression.none, .lz4] {
      let encoder = try TileEncoder(width: width, height: height, bytesPerRow: rowBytes)
      let decoder = try TileDecoder(width: width, height: height)
      var full = initial
      for i in stride(from: 0, to: full.count, by: 4) {
        full[i] = 24
        full[i + 1] = 80
        full[i + 2] = 160
        full[i + 3] = 255
      }
      encoder.accumulateDirtyRects(nil)
      let e0 = DispatchTime.now().uptimeNanoseconds
      let fullFragments = try full.withUnsafeBytes {
        try encoder.encode(
          baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 1, compression: mode,
          nowNanoseconds: 2_000_000_000)
      }
      let fullEncode = DispatchTime.now().uptimeNanoseconds - e0
      var display = [UInt8](repeating: 0, count: rowBytes * height)
      let d0 = DispatchTime.now().uptimeNanoseconds
      for f in fullFragments {
        _ = try display.withUnsafeMutableBytes {
          try decoder.apply(f, to: $0.baseAddress!, bytesPerRow: rowBytes, bufferID: 0)
        }
      }
      let fullDecode = DispatchTime.now().uptimeNanoseconds - d0
      XCTAssertEqual(display, full)
      full[0] = 25
      encoder.accumulateDirtyRects([CGRect(x: 0, y: 0, width: 1, height: 1)])
      let e1 = DispatchTime.now().uptimeNanoseconds
      let oneFragments = try full.withUnsafeBytes {
        try encoder.encode(
          baseAddress: $0.baseAddress!, frame: 2, captureTimeNanoseconds: 2, compression: mode,
          nowNanoseconds: 2_000_000_001)
      }
      let oneEncode = DispatchTime.now().uptimeNanoseconds - e1
      let d1 = DispatchTime.now().uptimeNanoseconds
      for f in oneFragments {
        _ = try display.withUnsafeMutableBytes {
          try decoder.apply(f, to: $0.baseAddress!, bytesPerRow: rowBytes, bufferID: 0)
        }
      }
      let oneDecode = DispatchTime.now().uptimeNanoseconds - d1
      let rawBytes = fullFragments.flatMap(\.tiles).reduce(0) { $0 + $1.bytes.count }
      print(
        "VIDEO_PERF mode=\(mode) full_encode_ns=\(fullEncode) full_decode_ns=\(fullDecode) one_tile_encode_ns=\(oneEncode) one_tile_decode_ns=\(oneDecode) full_wire_bytes=\(rawBytes) compression_ratio=\(Double(rawBytes)/Double(width*height*4))"
      )
    }
  }

  func testRecordConnectionLoopbackFullFramePerformanceAt3024x1964() throws {
    let width = 3024
    let height = 1964
    let rowBytes = width * 4
    var pixels = [UInt8](repeating: 0, count: rowBytes * height)
    for offset in stride(from: 0, to: pixels.count, by: 4) {
      pixels[offset] = 24
      pixels[offset + 1] = 80
      pixels[offset + 2] = 160
      pixels[offset + 3] = 255
    }
    let encoder = try TileEncoder(width: width, height: height, bytesPerRow: rowBytes)
    encoder.accumulateDirtyRects(nil)
    let fragments = try pixels.withUnsafeBytes {
      try encoder.encode(
        baseAddress: $0.baseAddress!, frame: 1, captureTimeNanoseconds: 1,
        compression: .none)
    }
    let interface = LinkInterface(name: "lo0")
    try interface.validate()
    let port = try unusedTCPPort()
    let listener = try TCPListener(interface: interface, port: port)
    defer { listener.close() }
    let key = Data(repeating: 0x61, count: 32)
    let senderSocket = try SocketTransport.connect(
      host: "127.0.0.1", port: port, interface: interface)
    let sender = RecordConnection(
      socket: senderSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
    let decoder = try TileDecoder(width: width, height: height)
    var display = [UInt8](repeating: 0, count: pixels.count)
    let finished = expectation(description: "loopback frame decoded")
    let start = DispatchTime.now().uptimeNanoseconds
    DispatchQueue.global().async {
      do {
        let receiverSocket = try listener.accept()
        defer { receiverSocket.close() }
        let receiver = RecordConnection(
          socket: receiverSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
        for _ in fragments {
          let (channel, payload) = try receiver.receive()
          XCTAssertEqual(channel, .video)
          let fragment = try VideoFragment.decode(payload)
          _ = try display.withUnsafeMutableBytes {
            try decoder.apply(fragment, to: $0.baseAddress!, bytesPerRow: rowBytes, bufferID: 0)
          }
        }
        finished.fulfill()
      } catch {
        XCTFail("\(error)")
        finished.fulfill()
      }
    }
    for fragment in fragments {
      try sender.send(.video, fragment.encoded)
    }
    wait(for: [finished], timeout: 30)
    let elapsed = DispatchTime.now().uptimeNanoseconds - start
    XCTAssertEqual(display, pixels)
    print(
      "RECORD_LOOPBACK interface=lo0 width=\(width) height=\(height) fragments=\(fragments.count) elapsed_ns=\(elapsed)"
    )
    senderSocket.close()
  }

  func testProbeArgumentsAcceptsInterfaceInDifferentPositions() throws {
    let before = try ProbeArguments.parse(["--interface", "en5", "main", "--throughput", "1024"])
    XCTAssertEqual(before.command, "main")
    XCTAssertEqual(before.interfaceName, "en5")
    XCTAssertEqual(before.options, ["--throughput", "1024"])

    let after = try ProbeArguments.parse(["main", "--throughput", "1024", "--interface", "en5"])
    XCTAssertEqual(after.command, "main")
    XCTAssertEqual(after.interfaceName, "en5")
    XCTAssertEqual(after.options, ["--throughput", "1024"])
  }

  func testProbeArgumentsRejectsMissingInterfaceValue() {
    XCTAssertThrowsError(try ProbeArguments.parse(["main", "--interface"])) { error in
      XCTAssertTrue(error.localizedDescription.contains("--interface"))
    }
  }

  func testProbeArgumentsValidatesInterfaceValuesAndEqualsForm() throws {
    XCTAssertEqual(try ProbeArguments.parse(["main"]).interfaceName, "bridge0")
    XCTAssertThrowsError(try ProbeArguments.parse(["main", "--interface", "--throughput"]))
    XCTAssertThrowsError(try ProbeArguments.parse(["main", "--interface", ""]))
    XCTAssertThrowsError(try ProbeArguments.parse(["main", "--interface", "  \t"]))
    XCTAssertThrowsError(try ProbeArguments.parse(["main", "--interface", "-en5"]))
    XCTAssertEqual(try ProbeArguments.parse(["main", "--interface=en5"]).interfaceName, "en5")
    XCTAssertThrowsError(try ProbeArguments.parse(["main", "--interface="]))
  }

  func testLinkInterfaceReportsMissingInterfaceName() {
    XCTAssertThrowsError(try LinkInterface(name: "mrprobe-nosuch0-test").validate()) { error in
      XCTAssertTrue(error.localizedDescription.contains("mrprobe-nosuch0-test"))
      XCTAssertTrue(error.localizedDescription.contains("見つかりません"))
    }
  }

  private func hello(_ value: UInt8 = 1, proto: UInt16 = 1) throws -> Hello {
    try Hello(
      proto: proto, staticKey: Data(repeating: value, count: 32),
      ephemeralKey: Data(repeating: value + 1, count: 32),
      nonce: Data(repeating: value + 2, count: 32))
  }

  private func unusedUDPPort() throws -> UInt16 {
    let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
    XCTAssertGreaterThanOrEqual(descriptor, 0)
    defer { Darwin.close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: in_addr_t(0))
    address.sin_port = 0
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    XCTAssertEqual(result, 0)
    var boundAddress = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &boundAddress) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(descriptor, $0, &length)
      }
    }
    XCTAssertEqual(nameResult, 0)
    return UInt16(bigEndian: boundAddress.sin_port)
  }

  private func unusedTCPPort() throws -> UInt16 {
    let descriptor = socket(AF_INET, SOCK_STREAM, 0)
    XCTAssertGreaterThanOrEqual(descriptor, 0)
    defer { Darwin.close(descriptor) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr = in_addr(s_addr: in_addr_t(0))
    address.sin_port = 0
    let result = withUnsafePointer(to: &address) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    XCTAssertEqual(result, 0)
    var boundAddress = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &boundAddress) { pointer in
      pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        getsockname(descriptor, $0, &length)
      }
    }
    XCTAssertEqual(nameResult, 0)
    return UInt16(bigEndian: boundAddress.sin_port)
  }

  private func storeNativeBytes<T>(_ value: T, into bytes: inout [UInt8], at offset: Int) {
    var value = value
    withUnsafeBytes(of: &value) { rawBytes in
      for index in 0..<rawBytes.count {
        bytes[offset + index] = rawBytes[index]
      }
    }
  }

  private func controlMessage(level: Int32, type: Int32, payload: [UInt8]) -> [UInt8] {
    let dataOffset = (MemoryLayout<cmsghdr>.size + 3) & ~3
    let messageLength = dataOffset + payload.count
    let alignedLength = (messageLength + 3) & ~3
    var bytes = [UInt8](repeating: 0, count: alignedLength)
    var header = cmsghdr()
    header.cmsg_len = UInt32(messageLength)
    header.cmsg_level = level
    header.cmsg_type = type
    withUnsafeBytes(of: &header) { rawHeader in
      for index in 0..<rawHeader.count {
        bytes[index] = rawHeader[index]
      }
    }
    for index in 0..<payload.count {
      bytes[dataOffset + index] = payload[index]
    }
    return bytes
  }

  private func linkAddressPayload(
    index: UInt16, family: UInt8 = UInt8(AF_LINK), length: Int? = nil
  ) -> [UInt8] {
    let familyOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_family) ?? 1
    let indexOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_index) ?? 2
    let payloadLength = length ?? max(familyOffset + 1, indexOffset + MemoryLayout<UInt16>.size)
    var payload = [UInt8](repeating: 0, count: payloadLength)
    storeNativeBytes(family, into: &payload, at: familyOffset)
    if payloadLength >= indexOffset + MemoryLayout<UInt16>.size {
      storeNativeBytes(index, into: &payload, at: indexOffset)
    }
    return payload
  }

  private func parsedReceiveInterfaceIndex(
    _ bytes: [UInt8], controlLength: Int? = nil, flags: Int32 = 0
  ) -> UInt32? {
    bytes.withUnsafeBytes {
      BeaconListener.parseReceiveInterfaceIndex(
        $0, controlLength: controlLength ?? bytes.count, messageFlags: flags)
    }
  }

  func testLinkInterfaceRejectsPacketsFromOtherInterfaceOrSubnet() throws {
    let interface = LinkInterface(name: "lo0")
    guard interface.index != 0 else { throw XCTSkip("loopback interface is unavailable") }
    let loopback = in_addr(s_addr: inet_addr("127.0.0.1"))
    let external = in_addr(s_addr: inet_addr("192.0.2.1"))
    XCTAssertTrue(interface.accepts(sourceInterfaceIndex: interface.index, sourceAddress: loopback))
    XCTAssertFalse(interface.accepts(sourceInterfaceIndex: 0, sourceAddress: loopback))
    XCTAssertFalse(
      interface.accepts(sourceInterfaceIndex: interface.index &+ 1, sourceAddress: loopback))
    XCTAssertFalse(
      interface.accepts(sourceInterfaceIndex: interface.index, sourceAddress: external))
  }

  func testLinkInterfaceParsesTruncatedIPv4NetmasksAndSubnets() throws {
    func parseMask(_ bytes: [UInt8]) -> in_addr_t? {
      bytes.withUnsafeBytes { LinkInterface.parseIPv4Netmask($0) }
    }
    func address(_ text: String) -> in_addr_t {
      inet_addr(text)
    }
    let afInet = UInt8(AF_INET)
    let afUnspec = UInt8(AF_UNSPEC)
    let mask16 = try XCTUnwrap(parseMask([6, afInet, 0, 0, 255, 255]))
    let mask8 = try XCTUnwrap(parseMask([5, afInet, 0, 0, 255]))
    XCTAssertTrue(
      LinkInterface.addressesMatchSubnet(
        localAddress: address("169.254.1.10"), remoteAddress: address("169.254.200.20"),
        netmask: mask16))
    XCTAssertFalse(
      LinkInterface.addressesMatchSubnet(
        localAddress: address("169.254.1.10"), remoteAddress: address("169.253.1.10"),
        netmask: mask16))
    XCTAssertFalse(
      LinkInterface.addressesMatchSubnet(
        localAddress: address("169.254.1.10"), remoteAddress: address("169.255.1.10"),
        netmask: mask16))
    XCTAssertEqual(mask8, address("255.0.0.0"))
    XCTAssertEqual(mask16, address("255.255.0.0"))
    XCTAssertEqual(parseMask([6, afUnspec, 0, 0, 255, 255]), mask16)
    XCTAssertNil(parseMask([0, afInet, 0, 0, 255, 255]))
    XCTAssertNil(parseMask([6, afInet, 0, 0, 0, 0]))
    XCTAssertFalse(
      LinkInterface.addressesMatchSubnet(
        localAddress: address("169.254.1.10"), remoteAddress: address("169.254.200.20"),
        netmask: 0))
    XCTAssertFalse(
      LinkInterface(name: "mrprobe-no-interface").accepts(
        sourceInterfaceIndex: 0, sourceAddress: in_addr(s_addr: address("169.254.1.10"))))
  }

  func testBeaconListenerParsesIPReceiveInterfaceControlMessages() throws {
    let payload = linkAddressPayload(index: 7)
    let first = controlMessage(level: SOL_SOCKET, type: 0, payload: [1])
    let second = controlMessage(level: IPPROTO_IP, type: IP_RECVIF, payload: payload)
    XCTAssertEqual(parsedReceiveInterfaceIndex(first + second), 7)
    XCTAssertNil(parsedReceiveInterfaceIndex(second, flags: Int32(MSG_CTRUNC)))
    XCTAssertNil(parsedReceiveInterfaceIndex(second, controlLength: 0))

    var zeroLength = second
    let lengthOffset = MemoryLayout<cmsghdr>.offset(of: \.cmsg_len) ?? 0
    storeNativeBytes(UInt32(0), into: &zeroLength, at: lengthOffset)
    XCTAssertNil(parsedReceiveInterfaceIndex(zeroLength))

    var outOfRangeLength = second
    storeNativeBytes(UInt32(second.count + 16), into: &outOfRangeLength, at: lengthOffset)
    XCTAssertNil(parsedReceiveInterfaceIndex(outOfRangeLength))

    let shortPayloadLength =
      (MemoryLayout<sockaddr_dl>.offset(of: \.sdl_index) ?? 2)
      + MemoryLayout<UInt16>.size - 1
    let short = controlMessage(
      level: IPPROTO_IP, type: IP_RECVIF,
      payload: linkAddressPayload(index: 7, length: shortPayloadLength))
    XCTAssertNil(parsedReceiveInterfaceIndex(short))

    let zeroIndex = controlMessage(
      level: IPPROTO_IP, type: IP_RECVIF, payload: linkAddressPayload(index: 0))
    XCTAssertNil(parsedReceiveInterfaceIndex(zeroIndex))

    let wrongFamily = controlMessage(
      level: IPPROTO_IP, type: IP_RECVIF,
      payload: linkAddressPayload(index: 7, family: UInt8(AF_INET)))
    XCTAssertNil(parsedReceiveInterfaceIndex(wrongFamily))
  }

  func testBeaconListenerReceivesKernelReportedLoopbackInterface() throws {
    let interface = LinkInterface(name: "lo0")
    guard interface.index != 0 else { throw XCTSkip("loopback interface is unavailable") }
    let port = try unusedUDPPort()
    let listener = try BeaconListener(interface: interface, port: port)
    defer { listener.close() }
    let sender = socket(AF_INET, SOCK_DGRAM, 0)
    XCTAssertGreaterThanOrEqual(sender, 0)
    defer { Darwin.close(sender) }
    var destination = sockaddr_in()
    destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    destination.sin_family = sa_family_t(AF_INET)
    destination.sin_port = port.bigEndian
    destination.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let data = Data("interface-index".utf8)
    let sent = data.withUnsafeBytes { bytes in
      withUnsafePointer(to: &destination) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
          sendto(
            sender, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)
          )
        }
      }
    }
    XCTAssertEqual(sent, data.count)
    let datagram = try XCTUnwrap(listener.receiveDatagram(timeout: 1))
    XCTAssertEqual(datagram.interfaceIndex, interface.index)
  }

  func testHKDFKnownInputMatchesManualExpansion() throws {
    let input = Data((0..<32).map(UInt8.init))
    let salt = Data((32..<64).map(UInt8.init))
    let info = Data("m2s".utf8)
    let prk = HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: salt))
    var blockInput = info
    blockInput.append(1)
    let manual = Data(
      HMAC<SHA256>.authenticationCode(for: blockInput, using: SymmetricKey(data: prk)))
    let key = HKDF<SHA256>.deriveKey(
      inputKeyMaterial: SymmetricKey(data: input), salt: salt, info: info, outputByteCount: 32
    )
    let cryptoKit = key.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: $0.count) }
    XCTAssertEqual(cryptoKit, manual)
  }

  func testHelloEncodingAndVersionMismatch() throws {
    let h = try hello()
    XCTAssertEqual(try Hello.decode(h.encoded()), h)
    XCTAssertNoThrow(try h.validateVersion())
    XCTAssertThrowsError(try hello(proto: 9).validateVersion())
    var padded = Data([0xff])
    padded.append(h.encoded())
    let slice = padded[1...]
    XCTAssertNotEqual(slice.startIndex, 0)
    XCTAssertEqual(try Hello.decode(slice), h)
  }

  func testSocketpairExchangesHello() throws {
    var fds = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
    let a = SocketTransport(fd: fds[0], interface: LinkInterface())
    let b = SocketTransport(fd: fds[1], interface: LinkInterface())
    let exp = expectation(description: "peer hello")
    DispatchQueue.global().async {
      do {
        try b.sendHello(try self.hello(8))
        exp.fulfill()
      } catch { XCTFail("\(error)") }
    }
    try a.sendHello(try hello())
    XCTAssertEqual(try a.receiveHello(), try hello(8))
    wait(for: [exp], timeout: 2)
    a.close()
    b.close()
  }

  func testSocketTransportRemoteAddressAndClosedSockets() throws {
    var unixDescriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &unixDescriptors), 0)
    let unixSocket = SocketTransport(fd: unixDescriptors[0], interface: LinkInterface())
    let unixPeer = SocketTransport(fd: unixDescriptors[1], interface: LinkInterface())
    XCTAssertNil(unixSocket.remoteAddress)
    unixSocket.close()
    XCTAssertNil(unixSocket.remoteAddress)
    unixPeer.close()

    let interface = LinkInterface(name: "lo0")
    guard interface.index != 0 else { throw XCTSkip("loopback interface is unavailable") }
    let port = try unusedTCPPort()
    let listener = try TCPListener(interface: interface, port: port)
    defer { listener.close() }
    let accepted = expectation(description: "accepted loopback peer")
    var acceptedAddress: String?
    DispatchQueue.global().async {
      do {
        let socket = try listener.accept()
        acceptedAddress = socket.remoteAddress
        socket.close()
        accepted.fulfill()
      } catch {
        XCTFail("\(error)")
      }
    }
    let client = try SocketTransport.connect(host: "127.0.0.1", port: port, interface: interface)
    XCTAssertEqual(client.remoteAddress, "127.0.0.1")
    wait(for: [accepted], timeout: 2)
    XCTAssertEqual(acceptedAddress, "127.0.0.1")
    client.close()
    XCTAssertNil(client.remoteAddress)
  }

  func testServeRequestsFailsWhenPeerDisconnectsWithoutBye() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let local = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let peer = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let key = Data(repeating: 0x73, count: 32)
    let connection = RecordConnection(
      socket: local, cipher: RecordCipher(sendKey: key, receiveKey: key))
    peer.close()
    XCTAssertThrowsError(try connection.serveRequests())
    local.close()
  }

  func testHandshakeKeyAgreementSASAndStaticSubstitutionFailsConfirm() throws {
    let a = HandshakeIdentity()
    let b = HandshakeIdentity()
    let (ah, ae) = try a.makeHello()
    let (bh, be) = try b.makeHello()
    let ak = try a.derive(local: ah, localEphemeral: ae, remote: bh, role: "main")
    let bk = try b.derive(local: bh, localEphemeral: be, remote: ah, role: "secondary")
    XCTAssertEqual(ak.sas, bk.sas)
    XCTAssertEqual(ak.m2s, bk.m2s)
    XCTAssertEqual(ak.s2m, bk.s2m)
    let forged = try Hello(
      staticKey: HandshakeIdentity().publicKey, ephemeralKey: bh.ephemeralKey, nonce: bh.nonce)
    XCTAssertNotEqual(forged.staticKey, bh.staticKey, "static")
    XCTAssertNotEqual(forged.encoded(), bh.encoded(), "hello")
    let fk = try a.derive(local: ah, localEphemeral: ae, remote: forged, role: "main")
    XCTAssertNotEqual(fk.transcript, ak.transcript, "transcript")
    XCTAssertNotEqual(fk.m2s, ak.m2s, "key")
    let confirm = try RecordCipher(sendKey: ak.m2s, receiveKey: ak.m2s).seal(
      channel: .control, payload: ControlMessage.confirm.encoded)
    XCTAssertThrowsError(try RecordCipher(sendKey: fk.s2m, receiveKey: fk.m2s).open(confirm))
  }

  func testSocketpairHandshakeConfirmAndMutualApproval() throws {
    var fds = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
    let a = SocketTransport(fd: fds[0], interface: LinkInterface())
    let b = SocketTransport(fd: fds[1], interface: LinkInterface())
    let ia = HandshakeIdentity()
    let ib = HandshakeIdentity()
    let serviceA = "com.mtkg.macRemote.tests.a.\(UUID().uuidString)"
    let serviceB = "com.mtkg.macRemote.tests.b.\(UUID().uuidString)"
    defer {
      try? IdentityStoreProvider.current.delete(service: serviceA)
      try? IdentityStoreProvider.current.delete(service: serviceB)
    }
    let done = expectation(description: "secondary approves")
    var secondarySAS = ""
    DispatchQueue.global().async {
      do {
        let (_, sas) = try Pairing.authenticate(
          socket: b, identity: ib, role: "secondary",
          approve: {
            secondarySAS = $0
            return true
          }, service: serviceB)
        XCTAssertFalse(sas.isEmpty)
        done.fulfill()
      } catch { XCTFail("\(error)") }
    }
    let (_, sas) = try Pairing.authenticate(
      socket: a, identity: ia, role: "main", approve: { _ in true }, service: serviceA)
    wait(for: [done], timeout: 4)
    XCTAssertEqual(sas, secondarySAS)
    let savedA = try XCTUnwrap(IdentityStoreProvider.current.load(service: serviceA))
    let savedB = try XCTUnwrap(IdentityStoreProvider.current.load(service: serviceB))
    XCTAssertEqual(
      try JSONDecoder().decode([PairedPeer].self, from: savedA).first?.key, ib.publicKey)
    XCTAssertEqual(
      try JSONDecoder().decode([PairedPeer].self, from: savedB).first?.key, ia.publicKey)
    a.close()
    b.close()
  }

  func testThroughputMeasurementOverSocketpair() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let clientSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let serverSocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let key = Data(repeating: 0x44, count: 32)
    let client = RecordConnection(
      socket: clientSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
    let server = RecordConnection(
      socket: serverSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
    let finished = expectation(description: "server handles measurement")
    var serverByeReason: String?
    DispatchQueue.global().async {
      do {
        serverByeReason = try server.serveRequests()
        finished.fulfill()
      } catch {
        XCTFail("\(error)")
      }
    }
    try client.send(.video, Data(repeating: 1, count: 8192))
    try client.send(.control, ControlMessage.throughputEnd.encoded)
    let (channel, payload) = try client.receive()
    XCTAssertEqual(channel, .control)
    XCTAssertEqual(try ControlMessage.decode(payload), .throughputBytes(8192))
    try client.send(.control, ControlMessage.bye("done").encoded)
    wait(for: [finished], timeout: 2)
    XCTAssertEqual(serverByeReason, "done")
    clientSocket.close()
    serverSocket.close()
  }

  func testOneSidedForgetRequiresApprovalOnBothPeers() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let mainSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let secondarySocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let mainIdentity = HandshakeIdentity()
    let secondaryIdentity = HandshakeIdentity()
    let mainService = "com.mtkg.macRemote.tests.main.\(UUID().uuidString)"
    let secondaryService = "com.mtkg.macRemote.tests.secondary.\(UUID().uuidString)"
    defer {
      try? IdentityStoreProvider.current.delete(service: mainService)
      try? IdentityStoreProvider.current.delete(service: secondaryService)
    }
    let stalePeer = PairedPeer(
      key: secondaryIdentity.publicKey, role: "secondary", name: "Secondary")
    let mainPeer = PairedPeer(
      key: mainIdentity.publicKey, role: "main", name: "Main")
    try IdentityStoreProvider.current.save(
      try JSONEncoder().encode([stalePeer]), service: mainService)
    try IdentityStoreProvider.current.save(
      try JSONEncoder().encode([mainPeer]), service: secondaryService)
    try Pairing.forget(service: secondaryService)

    let callbackLock = NSLock()
    var mainApprovalCount = 0
    var secondaryApprovalCount = 0
    let finished = expectation(description: "secondary re-pairs after forget")
    DispatchQueue.global().async {
      do {
        let (_, _) = try Pairing.authenticate(
          socket: secondarySocket,
          identity: secondaryIdentity,
          role: "secondary",
          approve: { _ in
            callbackLock.lock()
            secondaryApprovalCount += 1
            callbackLock.unlock()
            return true
          },
          service: secondaryService)
        finished.fulfill()
      } catch {
        XCTFail("\(error)")
      }
    }
    let (_, _) = try Pairing.authenticate(
      socket: mainSocket,
      identity: mainIdentity,
      role: "main",
      approve: { _ in
        callbackLock.lock()
        mainApprovalCount += 1
        callbackLock.unlock()
        return true
      },
      service: mainService)
    wait(for: [finished], timeout: 4)
    XCTAssertEqual(mainApprovalCount, 1)
    XCTAssertEqual(secondaryApprovalCount, 1)
    XCTAssertEqual(
      try JSONDecoder().decode(
        [PairedPeer].self,
        from: XCTUnwrap(IdentityStoreProvider.current.load(service: secondaryService))
      ).first?.key,
      mainIdentity.publicKey)
    mainSocket.close()
    secondarySocket.close()
  }

  func testRecordAcceptsMaximumPayloadRoundTrip() throws {
    let key = Data(repeating: 0x39, count: 32)
    let sender = RecordCipher(sendKey: key, receiveKey: key)
    let receiver = RecordCipher(sendKey: key, receiveKey: key)
    let payload = Data(repeating: 0xa5, count: 4 * 1024 * 1024 - 1)
    let record = try sender.seal(channel: .video, payload: payload)
    XCTAssertEqual(record.count, 4 * 1024 * 1024 + 20)
    let (channel, decoded) = try receiver.open(record)
    XCTAssertEqual(channel, .video)
    XCTAssertEqual(decoded, payload)
  }

  func testConcurrentRecordSendsPreserveWireAndCounterOrder() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let senderSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let receiverSocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let key = Data(repeating: 0x62, count: 32)
    let sender = RecordConnection(
      socket: senderSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
    let receiver = RecordConnection(
      socket: receiverSocket, cipher: RecordCipher(sendKey: key, receiveKey: key))
    let group = DispatchGroup()
    let errors = NSLock()
    var sendFailed = false
    for sequence in 0..<64 {
      group.enter()
      DispatchQueue.global().async {
        defer { group.leave() }
        do {
          try sender.send(.control, Data(String(sequence).utf8))
        } catch {
          errors.lock()
          sendFailed = true
          errors.unlock()
        }
      }
    }
    var received = Set<String>()
    for _ in 0..<64 {
      let (channel, payload) = try receiver.receive()
      XCTAssertEqual(channel, .control)
      received.insert(String(decoding: payload, as: UTF8.self))
    }
    group.wait()
    XCTAssertFalse(sendFailed)
    XCTAssertEqual(received.count, 64)
    senderSocket.close()
    receiverSocket.close()
  }

  func testPairedPeersSkipApproval() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let mainSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let secondarySocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let mainIdentity = HandshakeIdentity()
    let secondaryIdentity = HandshakeIdentity()
    let mainService = "com.mtkg.macRemote.tests.paired.main.\(UUID().uuidString)"
    let secondaryService = "com.mtkg.macRemote.tests.paired.secondary.\(UUID().uuidString)"
    defer {
      try? IdentityStoreProvider.current.delete(service: mainService)
      try? IdentityStoreProvider.current.delete(service: secondaryService)
    }
    try IdentityStoreProvider.current.save(
      try JSONEncoder().encode([
        PairedPeer(key: secondaryIdentity.publicKey, role: "secondary", name: "Secondary")
      ]),
      service: mainService)
    try IdentityStoreProvider.current.save(
      try JSONEncoder().encode([
        PairedPeer(key: mainIdentity.publicKey, role: "main", name: "Main")
      ]),
      service: secondaryService)
    let finished = expectation(description: "paired secondary connects")
    DispatchQueue.global().async {
      do {
        _ = try Pairing.authenticate(
          socket: secondarySocket,
          identity: secondaryIdentity,
          role: "secondary",
          approve: { _ in
            XCTFail("approval must be skipped")
            return false
          },
          service: secondaryService)
        finished.fulfill()
      } catch {
        XCTFail("\(error)")
      }
    }
    _ = try Pairing.authenticate(
      socket: mainSocket,
      identity: mainIdentity,
      role: "main",
      approve: { _ in
        XCTFail("approval must be skipped")
        return false
      },
      service: mainService)
    wait(for: [finished], timeout: 3)
    mainSocket.close()
    secondarySocket.close()
  }

  func testRejectedSASFailsBothSidesWithoutSavingKeys() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let mainSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let secondarySocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let mainIdentity = HandshakeIdentity()
    let secondaryIdentity = HandshakeIdentity()
    let mainService = "com.mtkg.macRemote.tests.reject.main.\(UUID().uuidString)"
    let secondaryService = "com.mtkg.macRemote.tests.reject.secondary.\(UUID().uuidString)"
    defer {
      try? IdentityStoreProvider.current.delete(service: mainService)
      try? IdentityStoreProvider.current.delete(service: secondaryService)
    }
    let finished = expectation(description: "secondary rejects")
    DispatchQueue.global().async {
      do {
        _ = try Pairing.authenticate(
          socket: secondarySocket,
          identity: secondaryIdentity,
          role: "secondary",
          approve: { _ in false },
          service: secondaryService)
        XCTFail("rejected SAS must fail authentication")
      } catch {
        finished.fulfill()
      }
    }
    XCTAssertThrowsError(
      try Pairing.authenticate(
        socket: mainSocket,
        identity: mainIdentity,
        role: "main",
        approve: { _ in false },
        service: mainService))
    wait(for: [finished], timeout: 3)
    XCTAssertNil(try IdentityStoreProvider.current.load(service: mainService))
    XCTAssertNil(try IdentityStoreProvider.current.load(service: secondaryService))

    var asymmetricDescriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &asymmetricDescriptors), 0)
    var noSigPipe: Int32 = 1
    for descriptor in asymmetricDescriptors {
      XCTAssertEqual(
        setsockopt(
          descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
          socklen_t(MemoryLayout<Int32>.size)), 0)
    }
    let approvingSocket = SocketTransport(
      fd: asymmetricDescriptors[0], interface: LinkInterface())
    let rejectingSocket = SocketTransport(
      fd: asymmetricDescriptors[1], interface: LinkInterface())
    let approvingService = "com.mtkg.macRemote.tests.reject.approving.\(UUID().uuidString)"
    let rejectingService = "com.mtkg.macRemote.tests.reject.rejecting.\(UUID().uuidString)"
    defer {
      try? IdentityStoreProvider.current.delete(service: approvingService)
      try? IdentityStoreProvider.current.delete(service: rejectingService)
      approvingSocket.close()
      rejectingSocket.close()
    }
    let asymmetricFinished = expectation(description: "rejecting side fails")
    DispatchQueue.global().async {
      do {
        _ = try Pairing.authenticate(
          socket: rejectingSocket,
          identity: HandshakeIdentity(),
          role: "secondary",
          approve: { _ in false },
          service: rejectingService)
        XCTFail("rejected SAS must fail authentication")
      } catch {
        asymmetricFinished.fulfill()
      }
    }
    XCTAssertThrowsError(
      try Pairing.authenticate(
        socket: approvingSocket,
        identity: HandshakeIdentity(),
        role: "main",
        approve: { _ in true },
        service: approvingService)
    ) { error in
      XCTAssertEqual(error as? RemoteError, .authenticationFailed)
    }
    wait(for: [asymmetricFinished], timeout: 3)
    XCTAssertNil(try IdentityStoreProvider.current.load(service: approvingService))
    XCTAssertNil(try IdentityStoreProvider.current.load(service: rejectingService))
  }

  func testPairingRejectsStaticKeySubstitutionOnSocketpair() throws {
    var descriptors = [Int32](repeating: -1, count: 2)
    XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors), 0)
    let mainSocket = SocketTransport(fd: descriptors[0], interface: LinkInterface())
    let forgedSocket = SocketTransport(fd: descriptors[1], interface: LinkInterface())
    let mainIdentity = HandshakeIdentity()
    let remoteIdentity = HandshakeIdentity()
    let substituteIdentity = HandshakeIdentity()
    let service = "com.mtkg.macRemote.tests.substitute.\(UUID().uuidString)"
    defer { try? IdentityStoreProvider.current.delete(service: service) }
    let forgedHelloSent = expectation(description: "forged confirm sent")
    DispatchQueue.global().async {
      do {
        let mainHello = try forgedSocket.receiveHello()
        let (remoteHello, ephemeral) = try remoteIdentity.makeHello()
        let forgedHello = try Hello(
          staticKey: substituteIdentity.publicKey,
          ephemeralKey: remoteHello.ephemeralKey,
          nonce: remoteHello.nonce)
        try forgedSocket.sendHello(forgedHello)
        let keys = try remoteIdentity.derive(
          local: forgedHello,
          localEphemeral: ephemeral,
          remote: mainHello,
          role: "secondary")
        let connection = RecordConnection(
          socket: forgedSocket,
          cipher: RecordCipher(sendKey: keys.s2m, receiveKey: keys.m2s))
        try connection.send(.control, ControlMessage.confirm.encoded)
        forgedHelloSent.fulfill()
      } catch {
        XCTFail("\(error)")
      }
    }
    XCTAssertThrowsError(
      try Pairing.authenticate(
        socket: mainSocket,
        identity: mainIdentity,
        role: "main",
        approve: { _ in true },
        service: service))
    wait(for: [forgedHelloSent], timeout: 3)
    XCTAssertNil(try IdentityStoreProvider.current.load(service: service))
    forgedSocket.close()
  }

  func testDiscoveryReceiveDeadlineWithContinuousLoopbackPackets() throws {
    let interface = LinkInterface(name: "lo0")
    guard interface.index != 0 else {
      throw XCTSkip("loopback interface is unavailable")
    }
    let sender = socket(AF_INET, SOCK_DGRAM, 0)
    XCTAssertGreaterThanOrEqual(sender, 0)
    let port = try unusedUDPPort()
    var destination = sockaddr_in()
    destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    destination.sin_family = sa_family_t(AF_INET)
    destination.sin_port = port.bigEndian
    destination.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let beacon = try Discovery.beaconData(
      role: "main", name: "Loopback", key: Data(repeating: 0x52, count: 32))
    let timerQueue = DispatchQueue(label: "MacRemoteCoreTests.discoveryDeadline.timer")
    let timer = DispatchSource.makeTimerSource(queue: timerQueue)
    timer.schedule(deadline: .now(), repeating: 0.1)
    timer.setEventHandler {
      beacon.withUnsafeBytes { bytes in
        withUnsafePointer(to: &destination) { pointer in
          pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
            _ = sendto(
              sender, bytes.baseAddress, bytes.count, 0, address,
              socklen_t(MemoryLayout<sockaddr_in>.size))
          }
        }
      }
    }
    timer.setCancelHandler { Darwin.close(sender) }
    timer.resume()
    defer {
      timer.cancel()
      timerQueue.sync {}
    }
    let start = ProcessInfo.processInfo.systemUptime
    let results = try Discovery.receive(interface: interface, timeout: 1.0, port: port)
    let elapsed = ProcessInfo.processInfo.systemUptime - start
    timer.cancel()
    timerQueue.sync {}
    XCTAssertTrue(results.isEmpty)
    XCTAssertLessThan(elapsed, 2.0)
  }

  func testDecodersAcceptDataSlicesWithNonzeroStartIndex() throws {
    let originalHello = try hello()
    var helloContainer = Data([0xff])
    helloContainer.append(originalHello.encoded())
    let helloSlice = helloContainer[1...]
    XCTAssertNotEqual(helloSlice.startIndex, 0)
    XCTAssertEqual(try Hello.decode(helloSlice), originalHello)

    let originalControl = ControlMessage.ping(123).encoded
    var controlContainer = Data([0xff])
    controlContainer.append(originalControl)
    let controlSlice = controlContainer[1...]
    XCTAssertEqual(try ControlMessage.decode(controlSlice), .ping(123))

    let key = Data(repeating: 0x28, count: 32)
    let record = try RecordCipher(sendKey: key, receiveKey: key)
      .seal(channel: .control, payload: originalControl)
    var recordContainer = Data([0xff])
    recordContainer.append(record)
    let recordSlice = recordContainer[1...]
    XCTAssertEqual(try RecordCipher(sendKey: key, receiveKey: key).open(recordSlice).0, .control)

    let beacon = try Discovery.beaconData(
      role: "main", name: "Slice", key: Data(repeating: 0x19, count: 32))
    var beaconContainer = Data([0xff])
    beaconContainer.append(beacon)
    let beaconSlice = beaconContainer[1...]
    XCTAssertNoThrow(
      try Discovery.decodeBeacon(
        beaconSlice, ownKey: nil, sourceIsLocal: false))
  }

  func testRecordRoundTripTamperOrderReplayAndLimit() throws {
    let key = Data(repeating: 8, count: 32)
    let tx = RecordCipher(sendKey: key, receiveKey: key)
    let rx = RecordCipher(sendKey: key, receiveKey: key)
    let one = try tx.seal(channel: .control, payload: Data("one".utf8))
    let two = try tx.seal(channel: .video, payload: Data("two".utf8))
    XCTAssertEqual(try rx.open(one).1, Data("one".utf8))
    XCTAssertThrowsError(try rx.open(one))
    XCTAssertThrowsError(try RecordCipher(sendKey: key, receiveKey: key).open(two))
    let altered = one.dropLast() + Data([one.last! ^ 1])
    XCTAssertThrowsError(try RecordCipher(sendKey: key, receiveKey: key).open(altered))
    XCTAssertThrowsError(
      try tx.seal(channel: .video, payload: Data(repeating: 0, count: 4 * 1024 * 1024)))
  }

  func testBeaconValidationIncludingServiceKeyNameAndSize() throws {
    let b = Beacon(role: "main", name: "Mac", key: Data(repeating: 0, count: 32))
    XCTAssertNoThrow(try b.validate())
    XCTAssertThrowsError(
      try Beacon(role: "main", name: "\n", key: Data(repeating: 0, count: 32)).validate())
    XCTAssertThrowsError(
      try Beacon(
        role: "main", name: String(repeating: "x", count: 65), key: Data(repeating: 0, count: 32)
      ).validate())
    XCTAssertThrowsError(try Beacon(role: "main", name: "Mac", key: Data([1])).validate())
    XCTAssertThrowsError(
      try Beacon(role: "other", name: "Mac", key: Data(repeating: 0, count: 32)).validate())
    XCTAssertThrowsError(
      try Beacon(role: "main", name: "", key: Data(repeating: 0, count: 32)).validate())
    XCTAssertThrowsError(try b.validate(ownKey: Data(repeating: 0, count: 32)))
    XCTAssertThrowsError(try b.validate(sourceIsLocal: true))
    let badJSON =
      "{\"svc\":\"other\",\"proto\":1," + "\"role\":\"main\",\"name\":\"Mac\","
      + "\"key\":\"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\","
      + "\"ready\":true}"
    let bad = Data(badJSON.utf8)
    XCTAssertThrowsError(try Discovery.decodeBeacon(bad, ownKey: nil, sourceIsLocal: false))
    XCTAssertThrowsError(
      try Discovery.decodeBeacon(Data(repeating: 0, count: 1025), ownKey: nil, sourceIsLocal: false)
    )
  }

  func testControlMessagesAndLatencyStatistics() throws {
    for m: ControlMessage in [
      .confirm, .approve, .reject, .peerState(true), .peerState(false), .ping(42), .pong(42),
      .bye("done"), .throughputEnd, .throughputBytes(1024),
      .videoStatistics(fpsMilli: 40_000, medianNanoseconds: 15_000_000, p95Nanoseconds: 27_000_000),
    ] {
      XCTAssertEqual(try ControlMessage.decode(m.encoded), m)
    }
    XCTAssertThrowsError(try ControlMessage.decode(Data([99])))
    let s = latencySummary([5, 1, 2, 3, 100])
    XCTAssertEqual(s.median, 3)
    XCTAssertEqual(s.p95, 100)
  }

  func testMemoryIdentityStoreRoundTripAndDelete() throws {
    let service = "com.mtkg.macRemote.tests.\(UUID().uuidString)"
    defer { try? IdentityStoreProvider.current.delete(service: service) }
    let value = Data("secret".utf8)
    try IdentityStoreProvider.current.save(value, service: service)
    XCTAssertEqual(try IdentityStoreProvider.current.load(service: service), value)
    try IdentityStoreProvider.current.delete(service: service)
    XCTAssertNil(try IdentityStoreProvider.current.load(service: service))
  }
}
