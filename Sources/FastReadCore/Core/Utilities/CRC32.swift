import Foundation
import zlib

public enum CRC32 {
    private static let maxChunkBytes = 64 * 1024 * 1024

    public static func compute(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { rawBuf -> UInt32 in
            guard let base = rawBuf.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            var c: uLong = 0
            var offset = 0
            while offset < rawBuf.count {
                let step = min(maxChunkBytes, rawBuf.count - offset)
                c = zlib.crc32(c, base.advanced(by: offset), uInt(step))
                offset += step
            }
            return UInt32(truncatingIfNeeded: c)
        }
    }
}
