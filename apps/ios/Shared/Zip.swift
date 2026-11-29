// Minimal ZIP reader: list entries and extract stored or deflated files, with ZIP64 support.
// iOS has no public unzip API; AudioVault delivers seasons as .zip files of MP3s.
// Shared by the app (Library) and the Mac CLI (`adlab unzip`, for testing).
import Compression
import Foundation

struct ZipEntry {
    let name: String
    let method: UInt16          // 0 stored, 8 deflate
    let compressedSize: UInt64
    let size: UInt64
    let localHeaderOffset: UInt64
    var isDirectory: Bool { name.hasSuffix("/") }
}

enum ZipError: Error, LocalizedError {
    case notZip, corrupt(String), unsupported(String)
    var errorDescription: String? {
        switch self {
        case .notZip: return "The download isn't a zip file."
        case .corrupt(let s): return "The zip file is damaged (\(s))."
        case .unsupported(let s): return "The zip file uses a format the app can't read (\(s))."
        }
    }
}

final class ZipArchive {
    let data: Data
    let entries: [ZipEntry]

    init(url: URL) throws {
        data = try Data(contentsOf: url, options: .alwaysMapped)
        entries = try ZipArchive.readDirectory(data)
    }

    private static func u16(_ d: Data, _ o: Int) -> UInt16 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt16.self) }.littleEndian }
    private static func u32(_ d: Data, _ o: Int) -> UInt32 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt32.self) }.littleEndian }
    private static func u64(_ d: Data, _ o: Int) -> UInt64 { d.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: o, as: UInt64.self) }.littleEndian }

    private static func readDirectory(_ d: Data) throws -> [ZipEntry] {
        guard d.count >= 22 else { throw ZipError.notZip }
        // End of central directory record: search backwards (it may be followed by a comment).
        var eocd = -1
        var i = d.count - 22
        let stop = max(0, d.count - 22 - 65_535)
        while i >= stop {
            if u32(d, i) == 0x0605_4b50 { eocd = i; break }
            i -= 1
        }
        guard eocd >= 0 else { throw ZipError.notZip }
        var count = UInt64(u16(d, eocd + 10))
        var cdOffset = UInt64(u32(d, eocd + 16))
        // ZIP64: locator just before the EOCD points at the ZIP64 EOCD record.
        if (count == 0xFFFF || cdOffset == 0xFFFF_FFFF), eocd >= 20, u32(d, eocd - 20) == 0x0706_4b50 {
            let z = Int(u64(d, eocd - 20 + 8))
            guard z + 56 <= d.count, u32(d, z) == 0x0606_4b50 else { throw ZipError.corrupt("zip64 record") }
            count = u64(d, z + 32)
            cdOffset = u64(d, z + 48)
        }
        var out: [ZipEntry] = []
        var p = Int(cdOffset)
        for _ in 0..<count {
            guard p + 46 <= d.count, u32(d, p) == 0x0201_4b50 else { throw ZipError.corrupt("directory") }
            let flags = u16(d, p + 8), method = u16(d, p + 10)
            var comp = UInt64(u32(d, p + 20)), size = UInt64(u32(d, p + 24))
            let nameLen = Int(u16(d, p + 28)), extraLen = Int(u16(d, p + 30)), commentLen = Int(u16(d, p + 32))
            var offset = UInt64(u32(d, p + 42))
            guard p + 46 + nameLen + extraLen <= d.count else { throw ZipError.corrupt("entry") }
            let nameData = d.subdata(in: (p + 46)..<(p + 46 + nameLen))
            let name = (flags & 0x0800 != 0 ? String(data: nameData, encoding: .utf8) : nil)
                ?? String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)
            // ZIP64 extra field: the 64-bit values, in order, for the fields that were 0xFFFFFFFF.
            var e = p + 46 + nameLen
            let eEnd = e + extraLen
            while e + 4 <= eEnd {
                let id = u16(d, e), len = Int(u16(d, e + 2))
                if id == 0x0001 {
                    var q = e + 4
                    if size == 0xFFFF_FFFF { size = u64(d, q); q += 8 }
                    if comp == 0xFFFF_FFFF { comp = u64(d, q); q += 8 }
                    if offset == 0xFFFF_FFFF { offset = u64(d, q); q += 8 }
                }
                e += 4 + len
            }
            out.append(ZipEntry(name: name, method: method, compressedSize: comp, size: size, localHeaderOffset: offset))
            p += 46 + nameLen + extraLen + commentLen
        }
        return out
    }

    /// Write one entry's contents to `dest`.
    func extract(_ entry: ZipEntry, to dest: URL) throws {
        let h = Int(entry.localHeaderOffset)
        guard h + 30 <= data.count, ZipArchive.u32(data, h) == 0x0403_4b50 else { throw ZipError.corrupt("local header") }
        let start = h + 30 + Int(ZipArchive.u16(data, h + 26)) + Int(ZipArchive.u16(data, h + 28))
        let end = start + Int(entry.compressedSize)
        guard end <= data.count else { throw ZipError.corrupt("data") }
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        let out = try FileHandle(forWritingTo: dest)
        defer { try? out.close() }
        switch entry.method {
        case 0:
            var o = start
            while o < end { let n = min(1 << 20, end - o); try out.write(contentsOf: data.subdata(in: o..<(o + n))); o += n }
        case 8:
            try inflate(start, end, to: out)
        default:
            throw ZipError.unsupported("method \(entry.method)")
        }
    }

    /// Raw deflate (COMPRESSION_ZLIB is raw DEFLATE, as zip uses), streamed in 1 MB chunks.
    private func inflate(_ start: Int, _ end: Int, to out: FileHandle) throws {
        let chunk = 1 << 20
        let dst = UnsafeMutablePointer<UInt8>.allocate(capacity: chunk)
        defer { dst.deallocate() }
        var stream = compression_stream(dst_ptr: dst, dst_size: chunk, src_ptr: UnsafePointer(dst), src_size: 0, state: nil)
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ZipError.unsupported("inflate")
        }
        defer { compression_stream_destroy(&stream) }
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            stream.src_ptr = base + start
            stream.src_size = end - start
            while true {
                stream.dst_ptr = dst; stream.dst_size = chunk
                let st = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                let n = chunk - stream.dst_size
                if n > 0 { try out.write(contentsOf: Data(bytes: dst, count: n)) }
                if st == COMPRESSION_STATUS_END { break }
                guard st == COMPRESSION_STATUS_OK else { throw ZipError.corrupt("deflate") }
                if n == 0 && stream.src_size == 0 { throw ZipError.corrupt("truncated") }
            }
        }
    }
}

// MARK: Naming episodes

/// "E07" from names like "[S15.E07] Title.mp3", "S15E07", "s15 e07", "1x07", "Episode 7".
/// nil if no episode number is found (a film, or an unusual name).
func episodeCode(from fileName: String) -> String? {
    let n = (fileName as NSString).deletingPathExtension
    let patterns = [#"[Ss]\d{1,2}\s*[\.\-_ ]?\s*[Ee](\d{1,3})"#, #"\b\d{1,2}[xX](\d{1,3})\b"#, #"(?i)\bep(?:isode)?\.?\s*(\d{1,3})\b"#]
    for p in patterns {
        if let r = n.range(of: p, options: .regularExpression),
           let m = try? NSRegularExpression(pattern: p).firstMatch(in: n, range: NSRange(r, in: n)),
           let g = Range(m.range(at: 1), in: n), let v = Int(n[g]) {
            return String(format: "E%02d", v)
        }
    }
    return nil
}

let audioExtensions: Set<String> = ["mp3", "m4a", "aac", "wav", "flac", "m4b"]   // what AVAudioFile can read
