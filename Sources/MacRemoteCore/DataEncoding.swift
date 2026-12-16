import Foundation

extension Data {
  mutating func appendUInt64(_ value: UInt64) {
    var bigEndian = value.bigEndian
    Swift.withUnsafeBytes(of: &bigEndian) { append(contentsOf: $0) }
  }

  mutating func appendBE(_ n: UInt16) {
    append(UInt8(n >> 8))
    append(UInt8(n & 255))
  }

  mutating func appendBE(_ n: UInt32) {
    append(contentsOf: [
      UInt8((n >> 24) & 0xff), UInt8((n >> 16) & 0xff),
      UInt8((n >> 8) & 0xff), UInt8(n & 0xff),
    ])
  }
}
