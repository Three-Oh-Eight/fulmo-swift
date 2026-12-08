import Foundation

/// One RFC 1952 gzip stream around Foundation's raw DEFLATE output.
enum Gzip {
  static func compress(_ data: Data) -> Data? {
    let deflated: Data
    do {
      deflated = try (data as NSData).compressed(using: .zlib) as Data
    } catch {
      return nil
    }
    // ID1 ID2 CM=deflate FLG=0 MTIME=0 XFL=0 OS=unknown
    var out = Data([0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xff])
    out.append(deflated)
    appendLittleEndian(crc32(data), to: &out)
    appendLittleEndian(UInt32(truncatingIfNeeded: data.count), to: &out)
    return out
  }

  static func crc32(_ data: Data) -> UInt32 {
    var crc: UInt32 = 0xffff_ffff
    for byte in data {
      crc = table[Int((crc ^ UInt32(byte)) & 0xff)] ^ (crc >> 8)
    }
    return crc ^ 0xffff_ffff
  }

  private static let table: [UInt32] = (0..<256).map { index in
    var value = UInt32(index)
    for _ in 0..<8 {
      value = (value & 1) != 0 ? 0xedb8_8320 ^ (value >> 1) : value >> 1
    }
    return value
  }

  private static func appendLittleEndian(_ value: UInt32, to data: inout Data) {
    for shift in stride(from: 0, to: 32, by: 8) {
      data.append(UInt8(truncatingIfNeeded: value >> UInt32(shift)))
    }
  }
}
