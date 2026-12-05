import Foundation

/// Minimal gzip (RFC 1952) reader on top of Foundation's raw-DEFLATE decompressor.
nonisolated enum Gzip {
    enum Failure: Error { case malformed }

    static func isGzip(_ data: Data) -> Bool {
        data.count >= 2 && data[data.startIndex] == 0x1f && data[data.startIndex + 1] == 0x8b
    }

    static func decompress(_ data: Data) throws -> Data {
        let bytes = [UInt8](data)
        guard bytes.count > 18, bytes[0] == 0x1f, bytes[1] == 0x8b, bytes[2] == 8 else {
            throw Failure.malformed
        }
        let flags = bytes[3]
        var i = 10
        if flags & 0x04 != 0 { // FEXTRA
            guard i + 2 <= bytes.count else { throw Failure.malformed }
            i += 2 + (Int(bytes[i]) | (Int(bytes[i + 1]) << 8))
        }
        if flags & 0x08 != 0 { // FNAME
            while i < bytes.count, bytes[i] != 0 { i += 1 }
            i += 1
        }
        if flags & 0x10 != 0 { // FCOMMENT
            while i < bytes.count, bytes[i] != 0 { i += 1 }
            i += 1
        }
        if flags & 0x02 != 0 { i += 2 } // FHCRC
        guard i < bytes.count - 8 else { throw Failure.malformed }

        // `.zlib` in Foundation means raw DEFLATE, which is exactly the gzip payload.
        let payload = Data(bytes[i..<(bytes.count - 8)]) as NSData
        return try payload.decompressed(using: .zlib) as Data
    }
}
