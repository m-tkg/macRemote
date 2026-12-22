import CoreGraphics
import XCTest

@testable import MacRemote
@testable import MacRemoteCore

final class MobileSupportTests: XCTestCase {
  func testTextInputEventRoundTripsAndRejectsControls() throws {
    let event = InputEvent.text(timestamp: 7, "こんにちは abc")
    XCTAssertEqual(try InputEvent.decode(event.encoded), event)

    let withNewline = InputEvent.text(timestamp: 1, "a\nb").encoded
    XCTAssertThrowsError(try InputEvent.decode(withNewline))
    XCTAssertThrowsError(try InputEvent.decode(InputEvent.text(timestamp: 1, "").encoded))
    var truncated = event.encoded
    truncated.removeLast()
    XCTAssertThrowsError(try InputEvent.decode(truncated))
  }

  func testTextEventsSplitLongTextAndDropControls() throws {
    let long = String(repeating: "あ", count: 500)  // 1,500 UTF-8 bytes
    let events = InputEvent.textEvents(long + "\t", timestamp: 3)
    XCTAssertEqual(events.count, 2)
    var joined = ""
    for event in events {
      guard case .text(_, let text) = event else { return XCTFail("not text") }
      XCTAssertTrue(InputEvent.isValidText(text))
      XCTAssertEqual(try InputEvent.decode(event.encoded), event)
      joined += text
    }
    XCTAssertEqual(joined, long)
    XCTAssertTrue(InputEvent.textEvents("\n\t", timestamp: 0).isEmpty)
  }

  func testReplayerPostsTextAsKeyPairsWithSurrogatesKeptTogether() {
    let text = String(repeating: "a", count: 15) + "😀" + "b"
    let events = InputReplayer.textEvents(text)
    // 15 + 2 + 1 = 18 UTF-16 units: the emoji does not fit in the first 16, so it starts chunk two.
    XCTAssertEqual(events.count, 4)
    XCTAssertEqual(events.map { $0.type }, [.keyDown, .keyUp, .keyDown, .keyUp])
  }

  func testBonjourRecordRoundTripsThroughTXTEntries() throws {
    let key = Data(repeating: 0xAB, count: 32)
    let record = BonjourPeerRecord(name: "Studio", key: key, ready: true, address: "192.0.2.10")
    let decoded = try BonjourPeerRecord(txtEntries: record.txtEntries)
    XCTAssertEqual(decoded, record)
    XCTAssertTrue(decoded.versionMatches)
    XCTAssertTrue(decoded.acceptsDisplayResize)
    // A v0.4.0 record has no feature flags.
    var oldEntries = record.txtEntries
    oldEntries["f"] = nil
    XCTAssertFalse(try BonjourPeerRecord(txtEntries: oldEntries).acceptsDisplayResize)

    // TXT bytes are length-prefixed key=value strings.
    var entries: [String: String] = [:]
    var bytes = [UInt8](record.txtData)[...]
    while let length = bytes.first {
      let entry = String(decoding: bytes.dropFirst().prefix(Int(length)), as: UTF8.self)
      let parts = entry.split(separator: "=", maxSplits: 1).map(String.init)
      entries[parts[0]] = parts[1]
      bytes = bytes.dropFirst(1 + Int(length))
    }
    XCTAssertEqual(entries, record.txtEntries)
  }

  func testBonjourRecordRejectsMalformedEntries() {
    let valid = BonjourPeerRecord(
      name: "Studio", key: Data(repeating: 1, count: 32), ready: false, address: "192.0.2.10"
    ).txtEntries
    for (field, value) in [("k", "c2hvcnQ="), ("a", "example.invalid"), ("r", "yes"),
                           ("n", ""), ("n", "a\u{7}b"), ("v", "x")] {
      var entries = valid
      entries[field] = value
      XCTAssertThrowsError(try BonjourPeerRecord(txtEntries: entries), field)
    }
    var missing = valid
    missing["a"] = nil
    XCTAssertThrowsError(try BonjourPeerRecord(txtEntries: missing))
  }

  func testBonjourRecordKeepsLongNamesWithinOneTXTEntry() {
    let record = BonjourPeerRecord(
      name: String(repeating: "名", count: 64), key: Data(repeating: 2, count: 32),
      ready: true, address: "192.0.2.10")
    XCTAssertLessThanOrEqual(("n=" + record.txtEntries["n"]!).utf8.count, 255)
  }

  func testMacKeyCodesForCharactersAndHIDUsages() {
    XCTAssertEqual(MacKeyCode.key(for: "c")?.code, 8)
    XCTAssertEqual(MacKeyCode.key(for: "C")?.shift, true)
    XCTAssertEqual(MacKeyCode.key(for: "?")?.code, 44)
    XCTAssertEqual(MacKeyCode.key(for: "?")?.shift, true)
    XCTAssertNil(MacKeyCode.key(for: "あ"))
    XCTAssertEqual(MacKeyCode.fromHIDUsage(0x04), 0)  // a
    XCTAssertEqual(MacKeyCode.fromHIDUsage(0x27), 29)  // 0
    XCTAssertEqual(MacKeyCode.fromHIDUsage(0x28), MacKeyCode.returnKey)
    XCTAssertEqual(MacKeyCode.fromHIDUsage(0x52), MacKeyCode.upArrow)
    XCTAssertEqual(MacKeyCode.fromHIDUsage(0xE3), MacKeyCode.command)
    XCTAssertEqual(MacKeyCode.fromHIDUsage(0x90), MacKeyCode.kana)
    XCTAssertEqual(MacKeyCode.modifierFlag(for: MacKeyCode.rightOption), MacKeyCode.Flag.option)
    // Every mapped non-modifier key passes Secondary's key validation.
    for usage in 0...0xFF {
      guard let code = MacKeyCode.fromHIDUsage(usage), MacKeyCode.modifierFlag(for: code) == nil
      else { continue }
      let event = InputEvent.key(timestamp: 0, code: code, isDown: true, flags: 0, isRepeat: false)
      XCTAssertNoThrow(try InputEvent.decode(event.encoded), "usage \(usage)")
    }
  }

  func testMobileAccessInterfacesPickRoutedLANLinks() {
    let candidates = [
      NetworkInterfaceCandidate(
        name: "en0", ipv4Addresses: ["169.254.3.4", "192.0.2.20"], isUp: true,
        isWired: false, isWireless: true, hasDefaultRoute: true, kind: .wifi),
      NetworkInterfaceCandidate(
        name: "bridge0", ipv4Addresses: ["192.0.2.30"], isUp: true, isWired: true,
        hasDefaultRoute: true),
      NetworkInterfaceCandidate(
        name: "en5", ipv4Addresses: ["169.254.9.9"], isUp: true, isWired: true),
      NetworkInterfaceCandidate(
        name: "utun4", ipv4Addresses: ["100.64.0.5"], isUp: true, isWired: false,
        hasDefaultRoute: true),
      NetworkInterfaceCandidate(
        name: "en7", ipv4Addresses: ["192.0.2.40"], isUp: false, isWired: true,
        hasDefaultRoute: true),
    ]
    let selected = NetworkInterfaceSelection.mobileAccessInterfaces(from: candidates)
    XCTAssertEqual(selected.map(\.candidate.name), ["en0"])
    XCTAssertEqual(selected.first?.address, "192.0.2.20")
  }

  func testOutgoingClipboardMessagesAdvanceTheSequence() throws {
    var state = ClipboardSyncState()
    state.begin(changeCount: 0)
    let first = try XCTUnwrap(state.outgoing("one"))
    let second = try XCTUnwrap(state.outgoing("two"))
    XCTAssertEqual(first.sequence + 1, second.sequence)
    XCTAssertNil(state.outgoing(String(repeating: "x", count: ClipboardMessage.maximumTextBytes + 1)))
  }
}

final class SessionAvailabilityTests: XCTestCase {
  func testBeaconCarriesBusyAndOldBeaconsAreNotBusy() throws {
    let key = Data(repeating: 7, count: 32)
    let busy = Beacon(role: "secondary", name: "Mac", key: key, ready: false, busy: true)
    let decoded = try JSONDecoder().decode(Beacon.self, from: JSONEncoder().encode(busy))
    XCTAssertTrue(decoded.isBusy)
    let old = #"{"svc":"macRemote","proto":2,"role":"secondary","name":"Mac","key":"\#(key.base64EncodedString())","ready":true}"#
    let oldBeacon = try JSONDecoder().decode(Beacon.self, from: Data(old.utf8))
    XCTAssertFalse(oldBeacon.isBusy)
    XCTAssertNil(oldBeacon.busy)
  }

  func testBonjourRecordCarriesBusy() throws {
    let key = Data(repeating: 3, count: 32)
    let record = BonjourPeerRecord(
      name: "Mac", key: key, ready: false, address: "192.0.2.10", busy: true)
    XCTAssertEqual(record.txtEntries["b"], "1")
    XCTAssertTrue(try BonjourPeerRecord(txtEntries: record.txtEntries).busy)
    var idle = record.txtEntries
    idle.removeValue(forKey: "b")
    XCTAssertFalse(try BonjourPeerRecord(txtEntries: idle).busy)
  }
}
