import Foundation

/// 统一错误类型
public struct LucidaError: Error, LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// 线程安全取消令牌（避免后台线程 DispatchQueue.main.sync 死锁）
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    public func reset() {
        lock.lock()
        cancelled = false
        lock.unlock()
    }
}

/// GPS 定位范围
public enum GeotagScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case selected = "selected"
    case projectAll = "project_all"

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .selected: return "当前选片"
        case .projectAll: return "本场全部原片"
        }
    }
}

/// 刷新实例 ID（XMP-xmpMM:InstanceID）范围
public enum InstanceIDScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case selectedFinals = "selected_finals"
    case projectFinals = "project_finals"
    case customFolder = "custom_folder"

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .selectedFinals: return "当前选片成片"
        case .projectFinals: return "本场全部成片"
        case .customFolder: return "自定义文件夹"
        }
    }
}

/// PureRAW 降噪模型
public enum DenoiseModel: String, Codable, CaseIterable, Identifiable, Sendable {
    case deepPrimeXD3 = "deepprime_xd3"
    case deepPrime3 = "deepprime3"

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .deepPrimeXD3: return "DeepPRIME XD3"
        case .deepPrime3: return "DeepPRIME 3"
        }
    }
    public var dxoEnumValue: Int {
        switch self {
        case .deepPrimeXD3: return 5
        case .deepPrime3: return 3
        }
    }
    public var filenameSuffix: String {
        switch self {
        case .deepPrimeXD3: return "_DeepPrimeXD3"
        case .deepPrime3: return "_DeepPrime3"
        }
    }
}

/// 导出色彩空间
public enum OutputColorSpace: String, Codable, CaseIterable, Identifiable, Sendable {
    case displayP3 = "display_p3"
    case sRGB = "srgb"

    public var id: String { rawValue }
    public var label: String {
        switch self {
        case .displayP3: return "Display P3"
        case .sRGB: return "sRGB"
        }
    }
    public var psProfileName: String {
        switch self {
        case .displayP3: return "Display P3"
        case .sRGB: return "sRGB IEC61966-2.1"
        }
    }
}

/// 处理阶段标识
public enum PipelineStageID: String, CaseIterable, Identifiable, Codable, Sendable {
    case geotag
    case denoise
    case exportFinal
    case refreshInstanceID
    case importPhotos
    case cloudSync

    public var id: String { rawValue }
    public var numberLabel: String {
        switch self {
        case .geotag: return "01"
        case .denoise: return "02"
        case .exportFinal: return "03"
        case .refreshInstanceID: return "04"
        case .importPhotos: return "05"
        case .cloudSync: return "06"
        }
    }
    public var title: String {
        switch self {
        case .geotag: return "定位标签"
        case .denoise: return "智能降噪"
        case .exportFinal: return "导出成片"
        case .refreshInstanceID: return "刷新实例 ID"
        case .importPhotos: return "导入照片"
        case .cloudSync: return "监看 iCloud"
        }
    }
}

public enum StageState: String, Sendable {
    case skipped, pending, running, done, warning, failed, cancelled

    public var label: String {
        switch self {
        case .skipped: return "本次关闭"
        case .pending: return "等待开始"
        case .running: return "处理中"
        case .done: return "已完成"
        case .warning: return "已完成（有提示）"
        case .failed: return "已停止"
        case .cancelled: return "已取消"
        }
    }
}

public struct StageProgress: Sendable, Equatable {
    public var stage: PipelineStageID
    public var state: StageState = .pending
    public var done: Int = 0
    public var total: Int = 0
    public var detail: String = "等待开始"
    public var throughput: String = ""
    public var destination: String = ""
    public var startedAt: Date? = nil
    public var endedAt: Date? = nil

    public var fraction: Double {
        if state == .done || state == .warning { return 1.0 }
        if state == .skipped { return 0.0 }
        guard total > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(done) / Double(total)))
    }

    public init(
        stage: PipelineStageID,
        state: StageState = .pending,
        done: Int = 0,
        total: Int = 0,
        detail: String = "等待开始",
        throughput: String = "",
        destination: String = "",
        startedAt: Date? = nil,
        endedAt: Date? = nil
    ) {
        self.stage = stage
        self.state = state
        self.done = done
        self.total = total
        self.detail = detail
        self.throughput = throughput
        self.destination = destination
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

/// Lightroom 选片条目
public struct SelectedPhotoItem: Codable, Sendable, Identifiable, Hashable {
    public let index: Int
    public let localId: String
    public let path: String
    public let isVirtualCopy: Bool

    public var id: Int { index }
    public var url: URL { URL(fileURLWithPath: path) }
    public var stem: String { url.deletingPathExtension().lastPathComponent }

    public init(index: Int, localId: String = "", path: String, isVirtualCopy: Bool = false) {
        self.index = index
        self.localId = localId
        self.path = path
        self.isVirtualCopy = isVirtualCopy
    }
}

/// 场次上下文
public struct ProjectContext: Sendable, Equatable {
    public var shootRoot: URL          // 如 /Volumes/NAS/Photos/20261129-SampleShoot
    public var shootName: String       // 如 20261129-SampleShoot
    public var cameraDir: URL          // 如 .../a7r6
    public var cameraName: String      // 如 a7r6
    public var denoisedDir: URL        // <cameraDir>/denoised
    public var finalDir: URL           // <cameraDir>/final（默认输出目录）
    public var legacyHeicDir: URL      // <cameraDir>/heic（只读兼容回退）
    public var detectedGpx: URL?       // 场次根目录自动发现的 .gpx
    public var allGpxFiles: [URL]      // 场次根目录全部 .gpx

    /// 读取已有成片时优先 final/，若无且老场次存在 heic/ 则只读兼容回退
    public var existingDeliverableDir: URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: finalDir.path) {
            return finalDir
        }
        if fm.fileExists(atPath: legacyHeicDir.path) {
            return legacyHeicDir
        }
        return finalDir
    }
}

/// GPS 预检摘要
public struct GPSPrecheckSummary: Sendable, Equatable {
    public var total: Int = 0
    public var tagged: Int = 0
    public var missing: Int = 0
    public var gpxName: String? = nil
    public var checking: Bool = false

    public init(total: Int = 0, tagged: Int = 0, missing: Int = 0, gpxName: String? = nil, checking: Bool = false) {
        self.total = total
        self.tagged = tagged
        self.missing = missing
        self.gpxName = gpxName
        self.checking = checking
    }
}

/// 持久化偏好配置（仅保存全局偏好，不持久化单场次临时路径以防跨场次串目录）
public struct LucidaConfig: Codable, Sendable, Equatable {
    public var geotagEnabled: Bool = false
    public var geotagScope: GeotagScope = .selected
    public var timezone: String = "+08:00"

    public var denoiseEnabled: Bool = false
    public var denoiseModel: DenoiseModel = .deepPrimeXD3
    public var denoiseLuminance: Int = 70
    public var denoiseDetails: Int = 65

    public var exportEnabled: Bool = true
    public var colorSpace: OutputColorSpace = .displayP3
    public var heicQuality: Int = 85

    public var refreshInstanceIDEnabled: Bool = false
    public var instanceIDScope: InstanceIDScope = .selectedFinals

    public var importPhotosEnabled: Bool = true
    public var autoAddToImportsAlbum: Bool = true
    public var monitorCloudEnabled: Bool = false

    public init() {}

    public var enabledStages: [PipelineStageID] {
        var list: [PipelineStageID] = []
        if geotagEnabled { list.append(.geotag) }
        if denoiseEnabled { list.append(.denoise) }
        if exportEnabled { list.append(.exportFinal) }
        if refreshInstanceIDEnabled { list.append(.refreshInstanceID) }
        if importPhotosEnabled { list.append(.importPhotos) }
        if monitorCloudEnabled { list.append(.cloudSync) }
        return list
    }

    public static let prefsKey = "io.github.taolar.Lucida.config.v2"

    public static func load() -> LucidaConfig {
        guard let data = UserDefaults.standard.data(forKey: prefsKey),
              let cfg = try? JSONDecoder().decode(LucidaConfig.self, from: data) else {
            return LucidaConfig()
        }
        return cfg
    }

    public func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.prefsKey)
        }
    }
}

/// Lightroom 传入的会话描述
public struct LightroomSessionInfo: Codable, Sendable {
    public let sessionId: String
    public let sessionDir: String
    public let catalogPath: String
    public let activeFolderPath: String?
    public let selectedPhotos: [SelectedPhotoItem]

    public init(
        sessionId: String,
        sessionDir: String,
        catalogPath: String,
        activeFolderPath: String? = nil,
        selectedPhotos: [SelectedPhotoItem]
    ) {
        self.sessionId = sessionId
        self.sessionDir = sessionDir
        self.catalogPath = catalogPath
        self.activeFolderPath = activeFolderPath
        self.selectedPhotos = selectedPhotos
    }
}
