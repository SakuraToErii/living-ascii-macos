import Foundation
import CryptoKit
import Compression
import Metal
import Darwin

enum CacheError: Error, LocalizedError {
    case invalidHeader(String)
    case ioFailed(String)
    case decompressionFailed(Int)
    case frameOutOfRange(Int, Int)

    var errorDescription: String? {
        switch self {
        case .invalidHeader(let msg): return "Invalid cache header: \(msg)"
        case .ioFailed(let msg): return "Cache I/O failed: \(msg)"
        case .decompressionFailed(let frame): return "LZ4 decompression failed for frame \(frame)"
        case .frameOutOfRange(let idx, let count): return "Frame \(idx) out of range (0..<\(count))"
        }
    }
}

enum CacheStore {
    static let cacheVersionV2: UInt32 = 2
    static let keyframeInterval: Int = 30
    static let defaultMaxDiskCacheBytes: UInt64 = 1_073_741_824 // 1 GB

    static var cacheDirectory: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("LivingAsciiWallpaper", isDirectory: true)
    }

    static func ensureCacheDirectory() throws {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
    }

    static func cacheFileURL(for config: RenderConfig) -> URL {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: config.imagePath)) ?? [:]
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let windStr = config.windDegrees.map { String(format: "%.4f", $0) } ?? "auto"

        var key = [
            "glyph-tone-v2",
            String(fileSize),
            String(format: "%.6f", mtime),
            config.imagePath,
            String(config.gridWidth),
            String(config.gridHeight),
            String(config.scale),
            String(config.fps),
            String(format: "%.4f", config.loopSeconds),
            windStr,
            String(format: "%.4f", config.lightDegrees),
            String(format: "%.4f", config.amp),
            String(format: "%.4f", config.density),
        ].joined(separator: "|")

        if config.effect != .grass {
            key += "|fx=\(config.effect.rawValue)"
        }

        let digest = SHA256.hash(data: Data(key.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return cacheDirectory.appendingPathComponent("\(hex).lacache")
    }

    static func isValidCache(at path: String, expectedCols: Int, expectedRows: Int, expectedFrames: Int, expectedFps: Int) -> Bool {
        guard let reader = try? CacheReader(path: path) else { return false }
        return reader.cols == expectedCols
            && reader.rows == expectedRows
            && reader.frameCount == expectedFrames
            && reader.fps == expectedFps
    }

    static func touchCacheFile(at path: String) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path)
    }

    private static func isCacheArtifact(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasSuffix(".lacache") || name.contains(".lacache.tmp.") || name.hasSuffix(".tmp")
    }

    static func isInsideCacheDirectory(_ path: String) -> Bool {
        let dirPath = cacheDirectory.standardizedFileURL.path
        let filePath = URL(fileURLWithPath: path).standardizedFileURL.path
        return filePath.hasPrefix(dirPath + "/")
    }

    static func diskCacheTotalBytes() -> UInt64 {
        let fm = FileManager.default
        let dir = cacheDirectory
        guard fm.fileExists(atPath: dir.path),
              let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
              )
        else { return 0 }

        var total: UInt64 = 0
        for url in items where isCacheArtifact(url) {
            if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
               let sz = values.fileSize, sz > 0 {
                total += UInt64(sz)
            }
        }
        return total
    }

    @discardableResult
    static func clearDiskCache(keeping keepPaths: Set<String> = []) -> UInt64 {
        let fm = FileManager.default
        let dir = cacheDirectory
        guard fm.fileExists(atPath: dir.path),
              let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey],
                options: [.skipsHiddenFiles]
              )
        else { return 0 }

        let standardizedKeep = Set(keepPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        var freed: UInt64 = 0
        for url in items where isCacheArtifact(url) {
            let stdPath = url.standardizedFileURL.path
            if standardizedKeep.contains(stdPath) { continue }
            let sz = UInt64(max(0, (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0))
            if (try? fm.removeItem(at: url)) != nil {
                freed += sz
            }
        }
        return freed
    }

    static func pruneDiskCacheIfNeeded(maxBytes: UInt64 = defaultMaxDiskCacheBytes, keeping keepPaths: Set<String> = []) {
        let fm = FileManager.default
        let dir = cacheDirectory
        guard fm.fileExists(atPath: dir.path),
              let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
              )
        else { return }

        let standardizedKeep = Set(keepPaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })

        struct CacheFileMeta {
            let url: URL
            let stdPath: String
            let size: UInt64
            let mtime: Date
        }

        var files: [CacheFileMeta] = []
        var total: UInt64 = 0
        for url in items where url.lastPathComponent.hasSuffix(".lacache") {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = UInt64(max(0, values?.fileSize ?? 0))
            let mtime = values?.contentModificationDate ?? .distantPast
            total += sz
            files.append(CacheFileMeta(url: url, stdPath: url.standardizedFileURL.path, size: sz, mtime: mtime))
        }

        guard total > maxBytes else { return }

        // Evict oldest modified files first (LRU), never deleting actively-kept files
        files.sort { $0.mtime < $1.mtime }
        for f in files {
            if total <= maxBytes { break }
            if standardizedKeep.contains(f.stdPath) { continue }
            if (try? fm.removeItem(at: f.url)) != nil {
                total = total >= f.size ? (total - f.size) : 0
            }
        }
    }

    static func clearAll() throws {
        _ = clearDiskCache()
    }
}

// ============================================================================
// Planar XOR-Delta + LZ4 Encoder (shared by InMemoryLoopBuilder & CacheWriter)
// ============================================================================

final class PlanarDeltaEncoder {
    let cols: Int
    let rows: Int
    let cells: Int
    let rawFrameBytes: Int

    private let prevPlanarRaw: UnsafeMutableRawPointer
    private let currPlanarRaw: UnsafeMutableRawPointer
    private let deltaPlanarRaw: UnsafeMutableRawPointer
    private let compScratchPtr: UnsafeMutablePointer<UInt8>
    private let compScratchCapacity: Int
    private let lz4EncodeWorkPtr: UnsafeMutableRawPointer?
    private var hasPrev: Bool = false
    private var lastEncodedFrameIndex: Int = -1

    init(cols: Int, rows: Int) {
        self.cols = cols
        self.rows = rows
        self.cells = cols * rows
        self.rawFrameBytes = self.cells * 8
        let allocBytes = max(8, self.rawFrameBytes)
        self.prevPlanarRaw = UnsafeMutableRawPointer.allocate(byteCount: allocBytes, alignment: 16)
        self.currPlanarRaw = UnsafeMutableRawPointer.allocate(byteCount: allocBytes, alignment: 16)
        self.deltaPlanarRaw = UnsafeMutableRawPointer.allocate(byteCount: allocBytes, alignment: 16)
        self.compScratchCapacity = max(64, self.rawFrameBytes + (self.rawFrameBytes / 16) + 1024)
        self.compScratchPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: self.compScratchCapacity)
        let workSize = compression_encode_scratch_buffer_size(COMPRESSION_LZ4)
        self.lz4EncodeWorkPtr = workSize > 0 ? UnsafeMutableRawPointer.allocate(byteCount: workSize, alignment: 16) : nil
    }

    deinit {
        prevPlanarRaw.deallocate()
        currPlanarRaw.deallocate()
        deltaPlanarRaw.deallocate()
        compScratchPtr.deallocate()
        lz4EncodeWorkPtr?.deallocate()
    }

    func encode(interleaved: UnsafeRawPointer, frameIndex: Int) -> (bytes: UnsafeBufferPointer<UInt8>, flag: UInt32) {
        let currPtr = currPlanarRaw.assumingMemoryBound(to: UInt8.self)
        let prevPtr = prevPlanarRaw.assumingMemoryBound(to: UInt8.self)
        let deltaPtr = deltaPlanarRaw.assumingMemoryBound(to: UInt8.self)

        // 1. Transpose interleaved 8-byte cells -> 8 contiguous byte planes
        let n = cells
        let p0 = currPtr
        let p1 = currPtr.advanced(by: n)
        let p2 = currPtr.advanced(by: n &* 2)
        let p3 = currPtr.advanced(by: n &* 3)
        let p4 = currPtr.advanced(by: n &* 4)
        let p5 = currPtr.advanced(by: n &* 5)
        let p6 = currPtr.advanced(by: n &* 6)
        let p7 = currPtr.advanced(by: n &* 7)
        for i in 0..<n {
            let word = interleaved.loadUnaligned(fromByteOffset: i &* 8, as: UInt64.self)
            p0[i] = UInt8(truncatingIfNeeded: word)
            p1[i] = UInt8(truncatingIfNeeded: word >> 8)
            p2[i] = UInt8(truncatingIfNeeded: word >> 16)
            p3[i] = UInt8(truncatingIfNeeded: word >> 24)
            p4[i] = UInt8(truncatingIfNeeded: word >> 32)
            p5[i] = UInt8(truncatingIfNeeded: word >> 40)
            p6[i] = UInt8(truncatingIfNeeded: word >> 48)
            p7[i] = UInt8(truncatingIfNeeded: word >> 56)
        }

        let isKeyframe = !hasPrev
            || (frameIndex % CacheStore.keyframeInterval == 0)
            || (frameIndex != lastEncodedFrameIndex + 1)

        if isKeyframe {
            let compSize = compression_encode_buffer(
                compScratchPtr,
                compScratchCapacity,
                currPtr,
                rawFrameBytes,
                lz4EncodeWorkPtr,
                COMPRESSION_LZ4
            )
            memcpy(prevPtr, currPtr, rawFrameBytes)
            hasPrev = true
            lastEncodedFrameIndex = frameIndex

            if compSize > 0 && compSize < (rawFrameBytes * 9) / 10 {
                return (UnsafeBufferPointer(start: compScratchPtr, count: compSize), FrameIndexEntry.flagPlanarKeyframe)
            } else {
                // storedSize == rawFrameBytes unambiguously means uncompressed planar keyframe
                return (UnsafeBufferPointer(start: currPtr, count: rawFrameBytes), FrameIndexEntry.flagPlanarKeyframe)
            }
        } else {
            // Word-wide 64-bit XOR: deltaPlanar = currPlanar ^ prevPlanar
            let wordCount = rawFrameBytes / 8
            let c64 = currPlanarRaw.assumingMemoryBound(to: UInt64.self)
            let p64 = prevPlanarRaw.assumingMemoryBound(to: UInt64.self)
            let d64 = deltaPlanarRaw.assumingMemoryBound(to: UInt64.self)
            for i in 0..<wordCount {
                d64[i] = c64[i] ^ p64[i]
            }
            memcpy(prevPtr, currPtr, rawFrameBytes)
            hasPrev = true
            lastEncodedFrameIndex = frameIndex

            let deltaCompSize = compression_encode_buffer(
                compScratchPtr,
                compScratchCapacity,
                deltaPtr,
                rawFrameBytes,
                lz4EncodeWorkPtr,
                COMPRESSION_LZ4
            )
            if deltaCompSize > 0 && deltaCompSize < (rawFrameBytes * 85) / 100 {
                return (UnsafeBufferPointer(start: compScratchPtr, count: deltaCompSize), FrameIndexEntry.flagPlanarDelta)
            }

            // Fall back to planar keyframe so worst-case never bloats and seek chains stay short
            let kfCompSize = compression_encode_buffer(
                compScratchPtr,
                compScratchCapacity,
                currPtr,
                rawFrameBytes,
                lz4EncodeWorkPtr,
                COMPRESSION_LZ4
            )
            if kfCompSize > 0 && kfCompSize < (rawFrameBytes * 9) / 10 {
                return (UnsafeBufferPointer(start: compScratchPtr, count: kfCompSize), FrameIndexEntry.flagPlanarKeyframe)
            } else {
                return (UnsafeBufferPointer(start: currPtr, count: rawFrameBytes), FrameIndexEntry.flagPlanarKeyframe)
            }
        }
    }
}

// ============================================================================
// Unified FrameLoopSource Protocol (implemented by InMemoryFrameLoop & CacheReader)
// ============================================================================

protocol FrameLoopSource: AnyObject {
    var cols: Int { get }
    var rows: Int { get }
    var frameCount: Int { get }
    var fps: Int { get }
    var rawFrameBytes: Int { get }
    var isInMemory: Bool { get }
    var totalStoredBytes: UInt64 { get }

    func frameFlag(at index: Int) -> UInt32
    func decodeRawPayload(at index: Int, into dst: UnsafeMutableRawPointer, dstCapacity: Int) -> Bool
    func decodeFrame(at index: Int, into dst: UnsafeMutableRawPointer, dstCapacity: Int) -> Bool
    func closeSource()
}

extension FrameLoopSource {
    func decodeFrame(at index: Int, into dst: UnsafeMutableRawPointer, dstCapacity: Int) -> Bool {
        guard frameCount > 0, dstCapacity >= rawFrameBytes else { return false }
        let idx = ((index % frameCount) + frameCount) % frameCount
        let flag = frameFlag(at: idx)

        // v1 interleaved frames decode directly into dst
        if flag == FrameIndexEntry.flagUncompressed || flag == FrameIndexEntry.flagLZ4 {
            return decodeRawPayload(at: idx, into: dst, dstCapacity: dstCapacity)
        }

        // v2 planar / XOR-delta frames: walk from nearest keyframe <= idx, XOR deltas, then de-planarize
        var kf = idx
        while kf > 0 && frameFlag(at: kf) != FrameIndexEntry.flagPlanarKeyframe {
            kf -= 1
        }
        guard frameFlag(at: kf) == FrameIndexEntry.flagPlanarKeyframe else { return false }

        let planarRaw = UnsafeMutableRawPointer.allocate(byteCount: max(8, rawFrameBytes), alignment: 16)
        defer { planarRaw.deallocate() }

        guard decodeRawPayload(at: kf, into: planarRaw, dstCapacity: rawFrameBytes) else {
            return false
        }

        if kf < idx {
            let deltaRaw = UnsafeMutableRawPointer.allocate(byteCount: max(8, rawFrameBytes), alignment: 16)
            defer { deltaRaw.deallocate() }
            let wordCount = rawFrameBytes / 8
            let p64 = planarRaw.assumingMemoryBound(to: UInt64.self)
            let d64 = deltaRaw.assumingMemoryBound(to: UInt64.self)

            for k in (kf + 1)...idx {
                let kFlag = frameFlag(at: k)
                if kFlag == FrameIndexEntry.flagPlanarKeyframe {
                    guard decodeRawPayload(at: k, into: planarRaw, dstCapacity: rawFrameBytes) else {
                        return false
                    }
                } else {
                    guard decodeRawPayload(at: k, into: deltaRaw, dstCapacity: rawFrameBytes) else {
                        return false
                    }
                    for w in 0..<wordCount {
                        p64[w] ^= d64[w]
                    }
                }
            }
        }

        // De-planarize 8 byte planes back into interleaved cols*rows*8 layout
        let cells = cols * rows
        let p0 = planarRaw.assumingMemoryBound(to: UInt8.self)
        let p1 = p0.advanced(by: cells)
        let p2 = p0.advanced(by: cells &* 2)
        let p3 = p0.advanced(by: cells &* 3)
        let p4 = p0.advanced(by: cells &* 4)
        let p5 = p0.advanced(by: cells &* 5)
        let p6 = p0.advanced(by: cells &* 6)
        let p7 = p0.advanced(by: cells &* 7)
        for i in 0..<cells {
            let word: UInt64 =
                UInt64(p0[i]) |
                (UInt64(p1[i]) << 8) |
                (UInt64(p2[i]) << 16) |
                (UInt64(p3[i]) << 24) |
                (UInt64(p4[i]) << 32) |
                (UInt64(p5[i]) << 40) |
                (UInt64(p6[i]) << 48) |
                (UInt64(p7[i]) << 56)
            dst.storeBytes(of: word, toByteOffset: i &* 8, as: UInt64.self)
        }
        return true
    }
}

// ============================================================================
// Zero-Disk In-Memory Frame Loop & Builder
// ============================================================================

final class InMemoryFrameLoop: FrameLoopSource {
    let cols: Int
    let rows: Int
    let frameCount: Int
    let fps: Int
    let rawFrameBytes: Int
    let isInMemory: Bool = true
    let isDirectInterleaved: Bool
    let totalStoredBytes: UInt64

    private let storage: MmapBuffer<UInt8>?
    private let entries: [FrameIndexEntry]
    private var lz4ScratchPtr: UnsafeMutablePointer<UInt8>?
    private var lz4DecodeWorkPtr: UnsafeMutableRawPointer?
    private let lock = NSLock()

    init(
        cols: Int,
        rows: Int,
        frameCount: Int,
        fps: Int,
        rawFrameBytes: Int,
        storage: MmapBuffer<UInt8>?,
        storedByteCount: Int,
        entries: [FrameIndexEntry],
        isDirectInterleaved: Bool = false
    ) {
        self.cols = cols
        self.rows = rows
        self.frameCount = frameCount
        self.fps = fps
        self.rawFrameBytes = rawFrameBytes
        self.storage = storage
        self.entries = entries
        self.totalStoredBytes = UInt64(max(0, storedByteCount))
        self.isDirectInterleaved = isDirectInterleaved
    }

    /// Wraps contiguous page-aligned anonymous RAM directly as a zero-copy GPU MTLBuffer.
    /// A replaced player can still have Metal commands in flight on the shared queue.
    func makeZeroCopyMetalBuffer(device: MTLDevice) -> MTLBuffer? {
        guard isDirectInterleaved, let mmapBuf = storage, mmapBuf.byteLength > 0 else { return nil }
        return device.makeBuffer(
            bytesNoCopy: mmapBuf.baseAddress,
            length: mmapBuf.byteLength,
            options: .storageModeShared,
            deallocator: { [mmapBuf] _, _ in withExtendedLifetime(mmapBuf) {} }
        )
    }

    deinit {
        closeSource()
    }

    func closeSource() {
        lock.lock()
        if let scratch = lz4ScratchPtr {
            scratch.deallocate()
            lz4ScratchPtr = nil
        }
        if let work = lz4DecodeWorkPtr {
            work.deallocate()
            lz4DecodeWorkPtr = nil
        }
        lock.unlock()
    }

    func frameFlag(at index: Int) -> UInt32 {
        guard frameCount > 0 else { return FrameIndexEntry.flagUncompressed }
        let idx = ((index % frameCount) + frameCount) % frameCount
        return entries[idx].flags
    }

    func decodeRawPayload(at index: Int, into dst: UnsafeMutableRawPointer, dstCapacity: Int) -> Bool {
        guard frameCount > 0, dstCapacity >= rawFrameBytes else { return false }
        let idx = ((index % frameCount) + frameCount) % frameCount
        let entry = entries[idx]
        let compSize = Int(entry.compressedSize)
        let offset = Int(entry.offset)
        guard offset >= 0, compSize >= 0, UInt64(offset + compSize) <= totalStoredBytes else {
            return false
        }

        let isCompressed: Bool
        switch entry.flags {
        case FrameIndexEntry.flagUncompressed:
            isCompressed = false
        case FrameIndexEntry.flagLZ4:
            isCompressed = true
        case FrameIndexEntry.flagPlanarKeyframe, FrameIndexEntry.flagPlanarDelta:
            isCompressed = (compSize < rawFrameBytes)
        default:
            return false
        }

        guard let mmapBuf = storage else { return false }

        lock.lock()
        defer { lock.unlock() }

        let payloadPtr = UnsafeRawPointer(mmapBuf.baseAddress).advanced(by: offset)
        if !isCompressed {
            guard compSize == rawFrameBytes else { return false }
            memcpy(dst, payloadPtr, rawFrameBytes)
            return true
        }
        let scratch: UnsafeMutablePointer<UInt8>
        if let existing = lz4ScratchPtr {
            scratch = existing
        } else {
            let allocated = UnsafeMutablePointer<UInt8>.allocate(capacity: rawFrameBytes)
            lz4ScratchPtr = allocated
            scratch = allocated
        }
        if lz4DecodeWorkPtr == nil {
            let workSize = compression_decode_scratch_buffer_size(COMPRESSION_LZ4)
            if workSize > 0 {
                lz4DecodeWorkPtr = UnsafeMutableRawPointer.allocate(byteCount: workSize, alignment: 16)
            }
        }
        let decoded = compression_decode_buffer(
            scratch,
            rawFrameBytes,
            payloadPtr.assumingMemoryBound(to: UInt8.self),
            compSize,
            lz4DecodeWorkPtr,
            COMPRESSION_LZ4
        )
        guard decoded == rawFrameBytes else { return false }
        memcpy(dst, scratch, rawFrameBytes)
        return true
    }
}

final class InMemoryLoopBuilder {
    private final class Slab {
        let buffer: MmapBuffer<UInt8>
        var used: Int = 0
        init?(capacity: Int) {
            guard let buf = MmapBuffer<UInt8>(count: capacity) else { return nil }
            self.buffer = buf
        }
    }

    private let cols: Int
    private let rows: Int
    private let frameCount: Int
    private let fps: Int
    private let rawFrameBytes: Int
    private let slabCapacity: Int
    private let directRawBuffer: MmapBuffer<UInt8>?
    private let encoder: PlanarDeltaEncoder?
    private var entries: [FrameIndexEntry]
    private var slabs: [Slab] = []
    private var totalBytes: Int = 0

    init(cols: Int, rows: Int, frameCount: Int, fps: Int, preferZeroCopyRaw: Bool = false) {
        self.cols = cols
        self.rows = rows
        self.frameCount = frameCount
        self.fps = fps
        self.rawFrameBytes = cols * 2 * rows * 4
        self.slabCapacity = max(4 * 1024 * 1024, self.rawFrameBytes)
        let totalRaw = self.rawFrameBytes * frameCount
        if preferZeroCopyRaw, totalRaw > 0, let rawBuf = MmapBuffer<UInt8>(count: totalRaw) {
            self.directRawBuffer = rawBuf
            self.encoder = nil
            self.totalBytes = totalRaw
        } else {
            self.directRawBuffer = nil
            self.encoder = PlanarDeltaEncoder(cols: cols, rows: rows)
        }
        self.entries = Array(
            repeating: FrameIndexEntry(offset: 0, compressedSize: 0, flags: 0),
            count: frameCount
        )
    }

    func writeFrame(index: Int, rawBytes: UnsafePointer<UInt8>) throws {
        guard index >= 0 && index < frameCount else {
            throw CacheError.frameOutOfRange(index, frameCount)
        }
        if let rawBuf = directRawBuffer {
            let offset = index * rawFrameBytes
            memcpy(rawBuf.baseAddress.advanced(by: offset), rawBytes, rawFrameBytes)
            entries[index] = FrameIndexEntry(
                offset: UInt64(offset),
                compressedSize: UInt32(rawFrameBytes),
                flags: FrameIndexEntry.flagUncompressed
            )
            return
        }

        guard let encoder else {
            throw CacheError.ioFailed("Missing encoder")
        }
        let (encoded, flag) = encoder.encode(interleaved: UnsafeRawPointer(rawBytes), frameIndex: index)
        guard let srcBase = encoded.baseAddress, encoded.count > 0 else {
            throw CacheError.ioFailed("PlanarDeltaEncoder returned empty payload for frame \(index)")
        }

        let need = encoded.count
        let slab: Slab
        if let last = slabs.last, last.used + need <= last.buffer.count {
            slab = last
        } else {
            let cap = max(slabCapacity, need)
            guard let next = Slab(capacity: cap) else {
                throw CacheError.ioFailed("MmapBuffer slab allocation failed (\(cap) bytes)")
            }
            slabs.append(next)
            slab = next
        }

        memcpy(slab.buffer.baseAddress.advanced(by: slab.used), srcBase, need)
        slab.used += need

        let offset = UInt64(totalBytes)
        totalBytes += need
        entries[index] = FrameIndexEntry(
            offset: offset,
            compressedSize: UInt32(need),
            flags: flag
        )
    }

    func finish() -> InMemoryFrameLoop {
        if let rawBuf = directRawBuffer {
            return InMemoryFrameLoop(
                cols: cols,
                rows: rows,
                frameCount: frameCount,
                fps: fps,
                rawFrameBytes: rawFrameBytes,
                storage: rawBuf,
                storedByteCount: totalBytes,
                entries: entries,
                isDirectInterleaved: true
            )
        }

        // Compact slabs into a single exact-size MmapBuffer and unmap slabs immediately
        let finalStorage: MmapBuffer<UInt8>?
        if totalBytes > 0, let compact = MmapBuffer<UInt8>(count: totalBytes) {
            var cursor = 0
            for slab in slabs {
                if slab.used > 0 {
                    memcpy(compact.baseAddress.advanced(by: cursor), slab.buffer.baseAddress, slab.used)
                    cursor += slab.used
                }
            }
            finalStorage = compact
        } else {
            finalStorage = nil
        }
        slabs.removeAll(keepingCapacity: false)

        return InMemoryFrameLoop(
            cols: cols,
            rows: rows,
            frameCount: frameCount,
            fps: fps,
            rawFrameBytes: rawFrameBytes,
            storage: finalStorage,
            storedByteCount: totalBytes,
            entries: entries,
            isDirectInterleaved: false
        )
    }
}

// ============================================================================
// Disk Cache Writer (.lacache v2 with Planar XOR-Delta + LZ4) & Reader (v1/v2)
// ============================================================================

final class CacheWriter {
    let finalPath: String
    private let tempPath: String
    private var fd: Int32 = -1
    private let cols: Int
    private let rows: Int
    private let frameCount: Int
    private let fps: Int
    private let rawFrameBytes: Int
    private let encoder: PlanarDeltaEncoder
    private var entries: [FrameIndexEntry]
    private var writeOffset: UInt64
    private var finalized = false

    init(finalPath: String, cols: Int, rows: Int, frameCount: Int, fps: Int) throws {
        self.finalPath = finalPath
        self.tempPath = finalPath + ".tmp.\(UUID().uuidString)"
        self.cols = cols
        self.rows = rows
        self.frameCount = frameCount
        self.fps = fps
        self.rawFrameBytes = cols * 2 * rows * 4
        self.encoder = PlanarDeltaEncoder(cols: cols, rows: rows)
        self.entries = Array(
            repeating: FrameIndexEntry(offset: 0, compressedSize: 0, flags: 0),
            count: frameCount
        )
        let headerAndIndexSize = CacheFileHeader.byteSize + frameCount * FrameIndexEntry.byteSize
        self.writeOffset = UInt64(headerAndIndexSize)

        let dirURL = URL(fileURLWithPath: finalPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let opened = open(tempPath, O_CREAT | O_TRUNC | O_WRONLY, S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH)
        if opened < 0 {
            throw CacheError.ioFailed("open(\(tempPath)) failed: errno=\(errno)")
        }
        self.fd = opened
        _ = fcntl(fd, F_NOCACHE, 1)

        // Reserve header + index table space
        if lseek(fd, off_t(headerAndIndexSize), SEEK_SET) < 0 {
            close(fd)
            fd = -1
            unlink(tempPath)
            throw CacheError.ioFailed("lseek failed: errno=\(errno)")
        }
    }

    deinit {
        abortIfNeeded()
    }

    func writeFrame(index: Int, rawBytes: UnsafePointer<UInt8>) throws {
        guard index >= 0 && index < frameCount else {
            throw CacheError.frameOutOfRange(index, frameCount)
        }
        guard fd >= 0 else {
            throw CacheError.ioFailed("CacheWriter is closed")
        }

        let (encoded, flag) = encoder.encode(interleaved: UnsafeRawPointer(rawBytes), frameIndex: index)
        guard let base = encoded.baseAddress, encoded.count > 0 else {
            throw CacheError.ioFailed("PlanarDeltaEncoder returned empty payload for frame \(index)")
        }

        try Self.writeAll(fd: fd, ptr: UnsafeRawPointer(base), count: encoded.count)
        entries[index] = FrameIndexEntry(
            offset: writeOffset,
            compressedSize: UInt32(encoded.count),
            flags: flag
        )
        writeOffset += UInt64(encoded.count)
    }

    func finish(keepingPaths: Set<String> = []) throws -> UInt64 {
        guard fd >= 0 else {
            throw CacheError.ioFailed("CacheWriter already closed")
        }

        var header = CacheFileHeader(
            cols: cols,
            rows: rows,
            frameCount: frameCount,
            fps: fps,
            rawFrameBytes: rawFrameBytes,
            version: CacheStore.cacheVersionV2
        )

        if lseek(fd, 0, SEEK_SET) < 0 {
            throw CacheError.ioFailed("lseek(0) failed: errno=\(errno)")
        }

        try withUnsafeBytes(of: &header) { buf in
            try Self.writeAll(fd: fd, ptr: buf.baseAddress!, count: CacheFileHeader.byteSize)
        }

        try entries.withUnsafeBytes { buf in
            try Self.writeAll(fd: fd, ptr: buf.baseAddress!, count: frameCount * FrameIndexEntry.byteSize)
        }

        if close(fd) != 0 {
            fd = -1
            unlink(tempPath)
            throw CacheError.ioFailed("close() failed: errno=\(errno)")
        }
        fd = -1

        if rename(tempPath, finalPath) != 0 {
            unlink(tempPath)
            throw CacheError.ioFailed("rename() failed: errno=\(errno)")
        }
        finalized = true

        if CacheStore.isInsideCacheDirectory(finalPath) {
            var keep = keepingPaths
            keep.insert(finalPath)
            CacheStore.pruneDiskCacheIfNeeded(maxBytes: CacheStore.defaultMaxDiskCacheBytes, keeping: keep)
        }
        return writeOffset
    }

    func abortIfNeeded() {
        if fd >= 0 {
            close(fd)
            fd = -1
        }
        if !finalized {
            unlink(tempPath)
            finalized = true
        }
    }

    private static func writeAll(fd: Int32, ptr: UnsafeRawPointer, count: Int) throws {
        var remaining = count
        var cursor = ptr
        while remaining > 0 {
            let written = write(fd, cursor, remaining)
            if written < 0 {
                if errno == EINTR { continue }
                throw CacheError.ioFailed("write() failed: errno=\(errno)")
            }
            if written == 0 {
                throw CacheError.ioFailed("write() returned 0")
            }
            remaining -= written
            cursor = cursor.advanced(by: written)
        }
    }
}

final class CacheReader: FrameLoopSource {
    let path: String
    let version: UInt32
    let cols: Int
    let rows: Int
    let frameCount: Int
    let fps: Int
    let rawFrameBytes: Int
    let fileSizeBytes: UInt64
    let isInMemory: Bool = false
    var totalStoredBytes: UInt64 { fileSizeBytes }

    private var mappedPtr: UnsafeRawPointer?
    private var mappedLength: Int = 0
    private var lz4ScratchPtr: UnsafeMutablePointer<UInt8>?
    private var lz4DecodeWorkPtr: UnsafeMutableRawPointer?
    private let entries: [FrameIndexEntry]
    private let lock = NSLock()

    init(path: String) throws {
        self.path = path
        let opened = open(path, O_RDONLY)
        if opened < 0 {
            throw CacheError.ioFailed("open(\(path)) failed: errno=\(errno)")
        }
        defer { close(opened) }

        var st = stat()
        guard fstat(opened, &st) == 0 else {
            throw CacheError.ioFailed("fstat failed: errno=\(errno)")
        }
        let fileLen = Int(max(0, st.st_size))
        guard fileLen >= CacheFileHeader.byteSize else {
            throw CacheError.invalidHeader("file too small")
        }
        self.fileSizeBytes = UInt64(fileLen)

        let rawMap = mmap(nil, fileLen, PROT_READ, MAP_SHARED, opened, 0)
        guard rawMap != MAP_FAILED, let base = rawMap else {
            throw CacheError.ioFailed("mmap failed: errno=\(errno)")
        }
        let ptr = UnsafeRawPointer(base)

        let header = ptr.loadUnaligned(as: CacheFileHeader.self)
        guard header.magic == CacheFileHeader.magicValue else {
            munmap(base, fileLen)
            throw CacheError.invalidHeader("bad magic \(String(header.magic, radix: 16))")
        }
        guard header.version == CacheFileHeader.versionV1 || header.version == CacheFileHeader.versionV2 else {
            munmap(base, fileLen)
            throw CacheError.invalidHeader("unsupported version \(header.version)")
        }

        let cols = Int(header.cols)
        let rows = Int(header.rows)
        let frameCount = Int(header.frameCount)
        let fps = Int(header.fps)
        let rawFrameBytes = Int(header.rawFrameBytes)
        let indexEnd = CacheFileHeader.byteSize + frameCount * FrameIndexEntry.byteSize
        guard cols > 0, rows > 0, frameCount > 0, fps > 0,
              rawFrameBytes == cols * 2 * rows * 4,
              indexEnd <= fileLen
        else {
            munmap(base, fileLen)
            throw CacheError.invalidHeader("corrupt dimensions")
        }

        var entries: [FrameIndexEntry] = []
        entries.reserveCapacity(frameCount)
        for i in 0..<frameCount {
            let e = ptr.loadUnaligned(
                fromByteOffset: CacheFileHeader.byteSize + i * FrameIndexEntry.byteSize,
                as: FrameIndexEntry.self
            )
            guard e.offset + UInt64(e.compressedSize) <= self.fileSizeBytes else {
                munmap(base, fileLen)
                throw CacheError.invalidHeader("frame entry exceeds file size")
            }
            entries.append(e)
        }

        self.version = header.version
        self.cols = cols
        self.rows = rows
        self.frameCount = frameCount
        self.fps = fps
        self.rawFrameBytes = rawFrameBytes
        self.entries = entries
        self.mappedPtr = ptr
        self.mappedLength = fileLen
    }

    deinit {
        closeFile()
    }

    func closeSource() {
        closeFile()
    }

    func closeFile() {
        lock.lock()
        defer { lock.unlock() }
        if let scratch = lz4ScratchPtr {
            scratch.deallocate()
            lz4ScratchPtr = nil
        }
        if let work = lz4DecodeWorkPtr {
            work.deallocate()
            lz4DecodeWorkPtr = nil
        }
        if let p = mappedPtr, mappedLength > 0 {
            munmap(UnsafeMutableRawPointer(mutating: p), mappedLength)
            mappedPtr = nil
            mappedLength = 0
        }
    }

    func frameFlag(at index: Int) -> UInt32 {
        guard frameCount > 0 else { return FrameIndexEntry.flagUncompressed }
        let idx = ((index % frameCount) + frameCount) % frameCount
        return entries[idx].flags
    }

    func decodeRawPayload(at index: Int, into dst: UnsafeMutableRawPointer, dstCapacity: Int) -> Bool {
        guard frameCount > 0, dstCapacity >= rawFrameBytes else { return false }
        lock.lock()
        defer { lock.unlock() }

        guard let base = mappedPtr else { return false }
        let idx = ((index % frameCount) + frameCount) % frameCount
        let entry = entries[idx]
        let compSize = Int(entry.compressedSize)
        let payloadPtr = base.advanced(by: Int(entry.offset))

        let isCompressed: Bool
        switch entry.flags {
        case FrameIndexEntry.flagUncompressed:
            isCompressed = false
        case FrameIndexEntry.flagLZ4:
            isCompressed = true
        case FrameIndexEntry.flagPlanarKeyframe, FrameIndexEntry.flagPlanarDelta:
            isCompressed = (compSize < rawFrameBytes)
        default:
            return false
        }

        if !isCompressed {
            guard compSize == rawFrameBytes else { return false }
            memcpy(dst, payloadPtr, rawFrameBytes)
            return true
        }

        // Decode LZ4 into cacheable scratch first so match back-references stay in L1/L2,
        // then stream sequentially into dst (which may be write-combined MTLBuffer).
        let scratch: UnsafeMutablePointer<UInt8>
        if let existing = lz4ScratchPtr {
            scratch = existing
        } else {
            let allocated = UnsafeMutablePointer<UInt8>.allocate(capacity: rawFrameBytes)
            lz4ScratchPtr = allocated
            scratch = allocated
        }
        if lz4DecodeWorkPtr == nil {
            let workSize = compression_decode_scratch_buffer_size(COMPRESSION_LZ4)
            if workSize > 0 {
                lz4DecodeWorkPtr = UnsafeMutableRawPointer.allocate(byteCount: workSize, alignment: 16)
            }
        }
        let decoded = compression_decode_buffer(
            scratch,
            rawFrameBytes,
            payloadPtr.assumingMemoryBound(to: UInt8.self),
            compSize,
            lz4DecodeWorkPtr,
            COMPRESSION_LZ4
        )
        guard decoded == rawFrameBytes else { return false }
        memcpy(dst, scratch, rawFrameBytes)
        return true
    }

    func decodeFrameInto(_ frameIndex: Int, destination: UnsafeMutableRawPointer) throws {
        let idx = ((frameIndex % frameCount) + frameCount) % frameCount
        guard decodeFrame(at: idx, into: destination, dstCapacity: rawFrameBytes) else {
            throw CacheError.decompressionFailed(idx)
        }
    }
}
