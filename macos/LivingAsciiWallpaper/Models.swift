import Foundation
import Darwin

enum PrefKey {
    static let imagePath = "la.imagePath"
    static let displayImages = "la.displayImages"
    static let style = "la.style"
    static let imageEffect = "la.imageEffect"
    static let scale = "la.scale"
    static let fps = "la.fps"
    static let autoPauseCovered = "la.autoPauseCovered"
    static let pauseLowPower = "la.pauseLowPower"
    static let zeroDiskMode = "la.zeroDiskMode"
}

enum GlyphStyle: String, CaseIterable, Codable {
    case pixel
    case vector
    case chars

    var menuTitle: String {
        switch self {
        case .pixel: return "像素笔画（5×7）"
        case .vector: return "连续矢量短线"
        case .chars: return "经典多字符 ASCII"
        }
    }
}

enum ImageEffect: String, CaseIterable, Codable, Hashable {
    case grass
    case breeze

    var displayName: String {
        switch self {
        case .grass: return "草浪摇曳（物理草叶）"
        case .breeze: return "微风轻拂（柔性吹拂）"
        }
    }

    var shortName: String {
        switch self {
        case .grass: return "草浪"
        case .breeze: return "微风"
        }
    }
}

enum PauseReason: Hashable {
    case userPaused
    case screenLocked
    case displayAsleep
    case desktopOccluded
    case lowPowerMode

    var displayLabel: String {
        switch self {
        case .userPaused: return "手动暂停"
        case .screenLocked: return "已锁屏"
        case .displayAsleep: return "显示器休眠"
        case .desktopOccluded: return "桌面被遮挡"
        case .lowPowerMode: return "低电量模式"
        }
    }
}

struct RenderConfig: Equatable, Hashable, Codable {
    var imagePath: String
    var gridWidth: Int
    var gridHeight: Int
    var scale: Int
    var fps: Int
    var loopSeconds: Float
    var windDegrees: Float?
    var lightDegrees: Float
    var amp: Float
    var density: Float
    var effect: ImageEffect = .grass

    init(
        imagePath: String,
        gridWidth: Int,
        gridHeight: Int,
        scale: Int = 2,
        fps: Int = 60,
        loopSeconds: Float = 12,
        windDegrees: Float? = nil,
        lightDegrees: Float = 130,
        amp: Float = 1.0,
        density: Float = 1.0,
        effect: ImageEffect = .grass
    ) {
        self.imagePath = imagePath
        self.gridWidth = max(2, (gridWidth / 2) * 2)
        self.gridHeight = max(2, (gridHeight / 2) * 2)
        self.scale = max(1, min(4, scale))
        self.fps = max(1, fps)
        self.loopSeconds = max(0.1, loopSeconds)
        self.windDegrees = windDegrees
        self.lightDegrees = lightDegrees
        self.amp = amp
        self.density = density
        self.effect = effect
    }

    var cellW: Int { GlyphData.cellW * scale }
    var cellH: Int { GlyphData.cellH * scale }
    var cols: Int { (gridWidth + cellW - 1) / cellW }
    var rows: Int { (gridHeight + cellH - 1) / cellH }
    var frameCount: Int { max(2, Int((loopSeconds * Float(fps)).rounded())) }
}

enum EngineState: Equatable {
    case idle
    case baking(progress: Double)
    case playing(cachePath: String, cols: Int, rows: Int, frameCount: Int, fps: Int)
    case failed(String)
}

// 32-byte binary header for .lacache files
struct CacheFileHeader {
    static let magicValue: UInt32 = 0x4C414331 // "LAC1"
    static let versionV1: UInt32 = 1
    static let versionV2: UInt32 = 2
    static let currentVersion: UInt32 = versionV2
    static let byteSize: Int = 32

    var magic: UInt32
    var version: UInt32
    var cols: UInt32
    var rows: UInt32
    var frameCount: UInt32
    var fps: UInt32
    var rawFrameBytes: UInt32
    var reserved: UInt32

    init(cols: Int, rows: Int, frameCount: Int, fps: Int, rawFrameBytes: Int, version: UInt32 = Self.currentVersion) {
        self.magic = Self.magicValue
        self.version = version
        self.cols = UInt32(cols)
        self.rows = UInt32(rows)
        self.frameCount = UInt32(frameCount)
        self.fps = UInt32(fps)
        self.rawFrameBytes = UInt32(rawFrameBytes)
        self.reserved = 0
    }
}

// 16-byte per-frame index entry
struct FrameIndexEntry {
    static let byteSize: Int = 16
    static let flagUncompressed: UInt32 = 0
    static let flagLZ4: UInt32 = 1
    static let flagPlanarKeyframe: UInt32 = 2
    static let flagPlanarDelta: UInt32 = 3

    var offset: UInt64
    var compressedSize: UInt32
    var flags: UInt32
}

struct MemoryStats {
    let physFootprintMB: Double
    let rssMB: Double

    static func current() -> MemoryStats {
        var vmInfo = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let vmResult = withUnsafeMutablePointer(to: &vmInfo) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &vmCount)
            }
        }
        let physBytes: UInt64 = (vmResult == KERN_SUCCESS) ? vmInfo.phys_footprint : 0

        var basicInfo = mach_task_basic_info_data_t()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let basicResult = withUnsafeMutablePointer(to: &basicInfo) { ptr -> kern_return_t in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &basicCount)
            }
        }
        let rssBytes: UInt64 = (basicResult == KERN_SUCCESS) ? UInt64(basicInfo.resident_size) : 0

        return MemoryStats(
            physFootprintMB: Double(physBytes) / (1024.0 * 1024.0),
            rssMB: Double(rssBytes) / (1024.0 * 1024.0)
        )
    }
}

// Direct anonymous mmap buffer for large temporary allocations (> 1 MB).
// Unlike Swift Array / libmalloc, munmap() returns 100% of physical pages
// immediately to the OS kernel instead of lingering in Malloc Large (empty).
final class MmapBuffer<T> {
    let count: Int
    let byteLength: Int
    let baseAddress: UnsafeMutablePointer<T>
    private let rawPtr: UnsafeMutableRawPointer

    init?(count: Int) {
        let len = max(1, count * MemoryLayout<T>.stride)
        let pageSize = Int(getpagesize())
        let aligned = ((len + pageSize - 1) / pageSize) * pageSize
        let ptr = mmap(nil, aligned, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        guard ptr != MAP_FAILED, let validPtr = ptr else { return nil }
        self.count = count
        self.byteLength = aligned
        self.rawPtr = validPtr
        self.baseAddress = validPtr.bindMemory(to: T.self, capacity: count)
    }

    subscript(index: Int) -> T {
        get { baseAddress[index] }
        set { baseAddress[index] = newValue }
    }

    deinit {
        munmap(rawPtr, byteLength)
    }
}
