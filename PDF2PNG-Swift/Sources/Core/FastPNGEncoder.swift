import Foundation
import Accelerate
import zlib

/// Cooperative cancellation flag shared with GCD parallel strip workers.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// Parallel-strip lossless RFC 2083 PNG encoder (vImage RGB24/RGBA32 + Sub + adaptive Z_RLE/Z_DEFAULT libz).
enum FastPNGEncoder {
    private struct ReadPtr: @unchecked Sendable { let ptr: UnsafePointer<UInt8> }
    private struct WritePtr<T>: @unchecked Sendable { let ptr: UnsafeMutablePointer<T> }
    private struct Strip { var bytes = Data(); var adler: uLong = 1; var rawLen = 0 }

    static func encodeRGBA(_ rgba: UnsafePointer<UInt8>, width: Int, height: Int, bytesPerRow: Int, dpi: Int, includeAlpha: Bool = false, maxStrips: Int = ProcessInfo.processInfo.activeProcessorCount, level: Int32 = 1) -> Data? {
        guard width > 0, height > 0, bytesPerRow >= width * 4 else { return nil }
        let src = ReadPtr(ptr: rgba), strips = max(1, min(maxStrips, height, max(1, (width * height) / 65_536)))
        return runStrips(w: width, h: height, dpi: dpi, alpha: includeAlpha, stripCount: strips, level: level, cancel: nil) { y0, y1, enc in
            enc(src.ptr + y0 * bytesPerRow, bytesPerRow, y1 - y0)
        }
    }

    static func encodeStrips(width: Int, height: Int, dpi: Int, includeAlpha: Bool, stripCount: Int, level: Int32 = 1, cancel: CancelFlag? = nil, renderStrip: @escaping @Sendable (Int, Int, UnsafeMutablePointer<UInt8>, Int) -> Bool) -> Data? {
        let (bpr, ov) = width.multipliedReportingOverflow(by: 4)
        guard width > 0, height > 0, !ov else { return nil }
        return runStrips(w: width, h: height, dpi: dpi, alpha: includeAlpha, stripCount: max(1, min(stripCount, height)), level: level, cancel: cancel) { y0, y1, enc in
            let sh = y1 - y0, (n, o2) = sh.multipliedReportingOverflow(by: bpr)
            guard !o2, n > 0 else { return nil }
            let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: n); defer { buf.deallocate() }
            return renderStrip(y0, y1, buf, bpr) ? enc(buf, bpr, sh) : nil
        }
    }

    private static func runStrips(w: Int, h: Int, dpi: Int, alpha: Bool, stripCount: Int, level: Int32, cancel: CancelFlag?, produce: @escaping @Sendable (Int, Int, (UnsafePointer<UInt8>, Int, Int) -> Strip?) -> Strip?) -> Data? {
        let bpp = alpha ? 4 : 3, rowBytes = 1 + w * bpp, pixelBytes = w * bpp
        var strips = [Strip](repeating: Strip(), count: stripCount)
        let ok = strips.withUnsafeMutableBufferPointer { resBuf -> Bool in
            let dst = WritePtr(ptr: resBuf.baseAddress!)
            let work: @Sendable (Int) -> Void = { idx in
                guard cancel?.isCancelled != true else { return }
                let y0 = idx * h / stripCount, y1 = (idx + 1) * h / stripCount, isFinal = idx == stripCount - 1
                guard let s = produce(y0, y1, { rgba, bpr, sh -> Strip? in
                    guard cancel?.isCancelled != true else { return nil }
                    let rawCount = sh * rowBytes, base = UnsafeMutablePointer<UInt8>.allocate(capacity: rawCount)
                    defer { base.deallocate() }
                    var sV = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: rgba), height: vImagePixelCount(sh), width: vImagePixelCount(w), rowBytes: bpr)
                    var dV = vImage_Buffer(data: base + 1, height: vImagePixelCount(sh), width: vImagePixelCount(w), rowBytes: rowBytes)
                    let err = alpha ? vImageUnpremultiplyData_RGBA8888(&sV, &dV, vImage_Flags(kvImageNoFlags)) : vImageConvert_RGBA8888toRGB888(&sV, &dV, vImage_Flags(kvImageNoFlags))
                    guard err == kvImageNoError else { return nil }
                    for y in 0..<sh { let r = base + y * rowBytes; r[0] = 1; var i = pixelBytes; while i > bpp { r[i] = r[i] &- r[i - bpp]; i -= 1 } }
                    guard cancel?.isCancelled != true else { return nil }
                    var ad = adler32(0, nil, 0); forEachChunk(rawCount) { ad = adler32(ad, base + $0, uInt($1)) }
                    guard let comp = deflateRaw(base, count: rawCount, level: level, strategy: chooseStrategy(base, count: rawCount), isFinal: isFinal) else { return nil }
                    return Strip(bytes: comp, adler: ad, rawLen: rawCount)
                }) else { return }
                dst.ptr[idx] = s
            }
            if stripCount == 1 { work(0) } else { DispatchQueue.concurrentPerform(iterations: stripCount, execute: work) }
            return cancel?.isCancelled != true && (0..<stripCount).allSatisfy { resBuf[$0].rawLen > 0 }
        }
        guard ok else { return nil }
        var idat = Data(capacity: strips.reduce(6) { $0 + $1.bytes.count }), adler = adler32(0, nil, 0)
        idat.append(contentsOf: [0x78, 0x01])
        for s in strips { idat.append(contentsOf: s.bytes); adler = adler32_combine(adler, s.adler, s.rawLen) }
        appendBE32(&idat, UInt32(adler & 0xFFFF_FFFF))
        var png = Data(capacity: idat.count + 128), ihdr = Data(capacity: 13), phys = Data(capacity: 9)
        png.append(contentsOf: [137, 80, 78, 71, 13, 10, 26, 10])
        appendBE32(&ihdr, UInt32(w)); appendBE32(&ihdr, UInt32(h)); ihdr.append(contentsOf: [8, alpha ? 6 : 2, 0, 0, 0])
        appendChunk(&png, [73, 72, 68, 82], ihdr); appendChunk(&png, [115, 82, 71, 66], Data([0]))
        let ppm = UInt32((Double(dpi) / 0.0254).rounded())
        appendBE32(&phys, ppm); appendBE32(&phys, ppm); phys.append(1)
        appendChunk(&png, [112, 72, 89, 115], phys)
        forEachChunk(idat.count) { appendChunk(&png, [73, 68, 65, 84], idat[$0..<($0 + $1)]) }
        appendChunk(&png, [73, 69, 78, 68], Data())
        return png
    }

    static func chooseStrategy(_ base: UnsafePointer<UInt8>, count: Int) -> Int32 {
        guard count > 0 else { return Z_DEFAULT_STRATEGY }
        let samples = min(256, count), step = max(1, count / samples)
        var zeros = 0, tested = 0, pos = step / 2
        while pos < count && tested < samples { if base[pos] == 0 { zeros += 1 }; pos += step; tested += 1 }
        return (tested > 0 && zeros * 100 >= tested * 75) ? Z_RLE : Z_DEFAULT_STRATEGY
    }

    private static func forEachChunk(_ total: Int, body: (Int, Int) -> Void) {
        var off = 0, step = Int(Int32.max); while off < total { let len = min(step, total - off); body(off, len); off += len }
    }

    private static func deflateRaw(_ base: UnsafePointer<UInt8>, count: Int, level: Int32, strategy: Int32, isFinal: Bool) -> Data? {
        var st = z_stream()
        guard deflateInit2_(&st, level, Z_DEFLATED, -15, 8, strategy, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&st) }
        let bound = Int(deflateBound(&st, uLong(count))) + 64, out = UnsafeMutablePointer<UInt8>.allocate(capacity: bound)
        defer { out.deallocate() }
        var rem = count, inOff = 0, outOff = 0, step = Int(Int32.max)
        while true {
            let n = min(step, rem), last = (rem - n) == 0
            st.next_in = UnsafeMutablePointer(mutating: base + inOff); st.avail_in = uInt(n)
            st.next_out = out + outOff; st.avail_out = uInt(min(step, bound - outOff))
            let code = deflate(&st, last ? (isFinal ? Z_FINISH : Z_SYNC_FLUSH) : Z_NO_FLUSH), used = n - Int(st.avail_in)
            inOff += used; rem -= used; outOff = Int(st.total_out)
            if last && (code == Z_STREAM_END || (code == Z_OK && !isFinal && st.avail_in == 0)) { return Data(bytes: out, count: outOff) }
            if code != Z_OK { return nil }
        }
    }

    @inline(__always) private static func appendBE32(_ out: inout Data, _ v: UInt32) { var be = v.bigEndian; withUnsafeBytes(of: &be) { out.append(contentsOf: $0) } }
    private static func appendChunk(_ out: inout Data, _ type: [UInt8], _ payload: Data) {
        appendBE32(&out, UInt32(payload.count)); out.append(contentsOf: type); out.append(payload)
        var crc = crc32(0, type, 4)
        payload.withUnsafeBytes { if let b = $0.bindMemory(to: Bytef.self).baseAddress { forEachChunk(payload.count) { crc = crc32(crc, b + $0, uInt($1)) } } }
        appendBE32(&out, UInt32(crc & 0xFFFF_FFFF))
    }
}
