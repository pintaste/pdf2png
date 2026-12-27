import Foundation
import Accelerate
import zlib

/// Parallel-strip lossless RFC 2083 PNG encoder (vImage NEON RGB24 / unpremultiplied RGBA32 + Sub + libz Z_SYNC_FLUSH).
enum FastPNGEncoder {
    private struct ReadPtr: @unchecked Sendable { let ptr: UnsafePointer<UInt8> }
    private struct WritePtr<T>: @unchecked Sendable { let ptr: UnsafeMutablePointer<T> }
    private struct Strip { var bytes = Data(); var adler: uLong = 1; var rawLen = 0 }

    static func encodeRGBA(
        _ rgba: UnsafePointer<UInt8>,
        width: Int,
        height: Int,
        bytesPerRow: Int,
        dpi: Int,
        includeAlpha: Bool = false,
        maxStrips: Int = ProcessInfo.processInfo.activeProcessorCount,
        level: Int32 = 1
    ) -> Data? {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }
        // Exact partition: 1 <= stripCount <= height guarantees h >= 1 per strip and final strip uses Z_FINISH.
        let stripCount = max(1, min(maxStrips, height, max(1, (width * height) / 65_536)))
        let bpp = includeAlpha ? 4 : 3
        let rowBytes = 1 + width * bpp
        let src = ReadPtr(ptr: rgba)
        var strips = [Strip](repeating: Strip(), count: stripCount)

        let ok = strips.withUnsafeMutableBufferPointer { resBuf -> Bool in
            let dst = WritePtr(ptr: resBuf.baseAddress!)
            let work: @Sendable (Int) -> Void = { idx in
                let y0 = idx * height / stripCount
                let h = (idx + 1) * height / stripCount - y0
                let rawCount = h * rowBytes
                let base = UnsafeMutablePointer<UInt8>.allocate(capacity: rawCount)
                defer { base.deallocate() }
                var sV = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: src.ptr + y0 * bytesPerRow), height: vImagePixelCount(h), width: vImagePixelCount(width), rowBytes: bytesPerRow)
                var dV = vImage_Buffer(data: base + 1, height: vImagePixelCount(h), width: vImagePixelCount(width), rowBytes: rowBytes)
                if includeAlpha {
                    guard vImageUnpremultiplyData_RGBA8888(&sV, &dV, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return }
                } else {
                    guard vImageConvert_RGBA8888toRGB888(&sV, &dV, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return }
                }
                let pixelBytes = width * bpp
                for y in 0..<h {
                    let row = base + y * rowBytes
                    row[0] = 1 // PNG Sub filter applied right-to-left in place (bpp stride)
                    var i = pixelBytes
                    while i > bpp { row[i] = row[i] &- row[i - bpp]; i -= 1 }
                }
                var adler = adler32(0, nil, 0)
                forEachChunk(rawCount) { off, len in adler = adler32(adler, base + off, uInt(len)) }
                if let comp = deflateRaw(base, count: rawCount, level: level, isFinal: idx == stripCount - 1) {
                    dst.ptr[idx] = Strip(bytes: comp, adler: adler, rawLen: rawCount)
                }
            }
            if stripCount == 1 { work(0) } else { DispatchQueue.concurrentPerform(iterations: stripCount, execute: work) }
            return (0..<stripCount).allSatisfy { resBuf[$0].rawLen > 0 }
        }
        guard ok else { return nil }

        // RFC 1950 zlib stream: CMF=0x78, FLG=0x01 (0x7801 % 31 == 0) + raw deflate blocks + combined Adler-32.
        var idat = Data(capacity: strips.reduce(6) { $0 + $1.bytes.count })
        idat.append(contentsOf: [0x78, 0x01])
        var adler = adler32(0, nil, 0)
        for s in strips {
            idat.append(contentsOf: s.bytes)
            adler = adler32_combine(adler, s.adler, s.rawLen)
        }
        appendBE32(&idat, UInt32(adler & 0xFFFF_FFFF))

        var png = Data(capacity: idat.count + 128)
        png.append(contentsOf: [137, 80, 78, 71, 13, 10, 26, 10])
        var ihdr = Data(capacity: 13)
        appendBE32(&ihdr, UInt32(width)); appendBE32(&ihdr, UInt32(height))
        ihdr.append(contentsOf: [8, includeAlpha ? 6 : 2, 0, 0, 0])
        appendChunk(&png, [73, 72, 68, 82], ihdr)
        appendChunk(&png, [115, 82, 71, 66], Data([0]))

        let ppm = UInt32((Double(dpi) / 0.0254).rounded())
        var phys = Data(capacity: 9)
        appendBE32(&phys, ppm); appendBE32(&phys, ppm); phys.append(1)
        appendChunk(&png, [112, 72, 89, 115], phys)

        forEachChunk(idat.count) { off, len in appendChunk(&png, [73, 68, 65, 84], idat[off..<(off + len)]) }
        appendChunk(&png, [73, 69, 78, 68], Data())
        return png
    }

    private static func forEachChunk(_ total: Int, body: (Int, Int) -> Void) {
        var off = 0
        let step = Int(Int32.max)
        while off < total {
            let len = min(step, total - off)
            body(off, len)
            off += len
        }
    }

    private static func deflateRaw(_ base: UnsafePointer<UInt8>, count: Int, level: Int32, isFinal: Bool) -> Data? {
        var st = z_stream()
        guard deflateInit2_(&st, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&st) }
        let bound = Int(deflateBound(&st, uLong(count))) + 64
        let outBase = UnsafeMutablePointer<UInt8>.allocate(capacity: bound)
        defer { outBase.deallocate() }
        var rem = count, inOff = 0, outOff = 0
        let step = Int(Int32.max)
        while true {
            let n = min(step, rem), last = (rem - n) == 0
            let flush: Int32 = last ? (isFinal ? Z_FINISH : Z_SYNC_FLUSH) : Z_NO_FLUSH
            st.next_in = UnsafeMutablePointer(mutating: base + inOff); st.avail_in = uInt(n)
            st.next_out = outBase + outOff; st.avail_out = uInt(min(step, bound - outOff))
            let code = deflate(&st, flush)
            let used = n - Int(st.avail_in)
            inOff += used; rem -= used; outOff = Int(st.total_out)
            if last && (code == Z_STREAM_END || (code == Z_OK && !isFinal && st.avail_in == 0)) {
                return Data(bytes: outBase, count: Int(st.total_out))
            }
            if code != Z_OK { return nil }
        }
    }

    @inline(__always) private static func appendBE32(_ out: inout Data, _ v: UInt32) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
    }

    private static func appendChunk(_ out: inout Data, _ type: [UInt8], _ payload: Data) {
        appendBE32(&out, UInt32(payload.count))
        out.append(contentsOf: type)
        out.append(payload)
        var crc = crc32(0, type, 4)
        payload.withUnsafeBytes { ptr in
            guard let base = ptr.bindMemory(to: Bytef.self).baseAddress else { return }
            forEachChunk(payload.count) { off, len in crc = crc32(crc, base + off, uInt(len)) }
        }
        appendBE32(&out, UInt32(crc & 0xFFFF_FFFF))
    }
}
