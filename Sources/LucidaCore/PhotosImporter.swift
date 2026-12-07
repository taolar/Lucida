import Foundation
import Photos
import SQLite3

/// 苹果「照片」原生预览严格正序入库 + PhotoKit 严格保序 `imports/YYYYMMDD-场次` 归档 + SQLite/PhotoKit 双层导后顺序自检与 iCloud 监控
public enum PhotosImporter {
    public static let appleEpochOffset: Double = 978307200.0
    public static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    /// 单个待导入文件的精确拍摄时刻与文件签名
    public struct CaptureInfo: Sendable, Equatable {
        public let url: URL
        public let filename: String
        public let fileSize: Int64
        public let utcEpoch: Double
        public let expectedAppleDateCreated: Double
        public let isVideo: Bool
        public let timeSource: String

        public init(
            url: URL,
            filename: String,
            fileSize: Int64,
            utcEpoch: Double,
            isVideo: Bool,
            timeSource: String
        ) {
            self.url = url
            self.filename = filename
            self.fileSize = fileSize
            self.utcEpoch = utcEpoch
            self.expectedAppleDateCreated = utcEpoch - PhotosImporter.appleEpochOffset
            self.isVideo = isVideo
            self.timeSource = timeSource
        }
    }

    /// `Photos.sqlite` 中单条活跃导入资产记录
    public struct SessionAssetRow: Sendable, Equatable {
        public let assetPK: Int64
        public let uuid: String
        public let origFilename: String
        public let origFileSize: Int64
        public let dateCreated: Double?
        public let addedDate: Double?
        public let width: Int
        public let height: Int
        public let sessionPK: Int64
    }

    /// 导后双层顺序自检报告（Imports 批次顺序 + imports/<场次> 相簿顺序）
    public struct OrderVerification: Sendable, Equatable {
        public let allOrdered: Bool
        public let sessionPK: Int64
        public let totalCount: Int
        public let sessionInversions: Int
        public let exactPositionalMatches: Int
        public let albumVerified: Bool
        public let albumInversions: Int
        public let firstFilename: String
        public let lastFilename: String
        public let inversionDetails: [String]
        public let summaryText: String
    }

    public struct ImportReceipt: Sendable {
        public let count: Int
        public let assetLocalIDs: [String]
        public let assetUUIDs: [String]
        public let albumName: String?
        public let albumPlaced: Bool
        public let submittedAt: Date
        public let verification: OrderVerification
    }

    public struct CloudStatus: Sendable {
        public let readyCount: Int
        public let totalCount: Int
        public let readyBytes: Int64
        public let totalBytes: Int64
        public let networkRateBytesPerSec: Double
    }

    /// 默认原生相册预览助手位置（由 build.py 签名安装，继承已授权的辅助功能权限）
    public static var helperAppURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Lucida/LucidaPhotosHelper.app", isDirectory: true)
    }

    /// 计算新场次相簿名在 `imports` 文件夹内保持严格 `YYYYMMDD-` 正序的插入索引
    public static func chronologicalInsertIndex(for albumName: String, existingTitles: [String]) -> Int {
        for (idx, title) in existingTitles.enumerated() {
            if albumName.localizedStandardCompare(title) == .orderedAscending {
                return idx
            }
        }
        return existingTitles.count
    }

    /// 将按任意顺序返回的资产数组严格重排为目标 `orderedIDs` 的顺序（彻底解决 PHAsset.fetchAssets 按 Z_PK 乱序问题）
    public static func reorderByIdentifier<T>(_ items: [T], orderedIDs: [String], idOf: (T) -> String) -> [T] {
        var map: [String: T] = [:]
        map.reserveCapacity(items.count)
        for item in items {
            let fullID = idOf(item)
            map[fullID] = item
            if let uuid = fullID.split(separator: "/").first {
                map[String(uuid)] = item
            }
        }
        var result: [T] = []
        result.reserveCapacity(orderedIDs.count)
        for target in orderedIDs {
            if let hit = map[target] {
                result.append(hit)
            } else if let uuid = target.split(separator: "/").first, let hit = map[String(uuid)] {
                result.append(hit)
            }
        }
        return result
    }

    /// 定位当前打开的 Photos.sqlite（只读模式，严禁写库）
    public static func activePhotosDatabase() throws -> URL {
        let defaultDB = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Photos Library.photoslibrary/database/Photos.sqlite")
        if let opened = detectPhotosProcessOpenedDatabase() {
            return opened
        }
        if FileManager.default.fileExists(atPath: defaultDB.path) {
            return defaultDB
        }
        throw LucidaError("未找到本机照片图库数据库：\(defaultDB.path)")
    }

    /// 通过 lsof 只读检测运行中的 Photos.app 实际打开的 Photos.sqlite 路径
    private static func detectPhotosProcessOpenedDatabase() -> URL? {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-x", "Photos"]
        let out = Pipe()
        pgrep.standardOutput = out
        pgrep.standardError = FileHandle.nullDevice
        try? pgrep.run()
        let pidData = out.fileHandleForReading.readDataToEndOfFile()
        pgrep.waitUntilExit()
        guard pgrep.terminationStatus == 0 else { return nil }
        let pids = (String(data: pidData, encoding: .utf8) ?? "")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard pids.count == 1 else { return nil }

        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-a", "-p", pids[0], "-Fn"]
        let lsofOut = Pipe()
        lsof.standardOutput = lsofOut
        lsof.standardError = FileHandle.nullDevice
        try? lsof.run()
        let lsofData = lsofOut.fileHandleForReading.readDataToEndOfFile()
        lsof.waitUntilExit()
        let text = String(data: lsofData, encoding: .utf8) ?? ""
        var candidates = Set<String>()
        for line in text.split(separator: "\n") {
            if line.hasPrefix("n/"), line.hasSuffix(".photoslibrary/database/Photos.sqlite") {
                candidates.insert(String(line.dropFirst()))
            }
        }
        if candidates.count == 1, let first = candidates.first {
            return URL(fileURLWithPath: first).standardizedFileURL
        }
        return nil
    }

    // MARK: - 精确拍摄时刻解析与正序排列

    /// 解析时区偏移字符串（例如 "+08:00"、"-0500"、"Z"）为秒数
    public static func parseTimezoneOffsetSeconds(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return nil }
        if s == "Z" || s == "z" { return 0 }
        let pattern = #"([+-])(\d{1,2}):?(\d{2})$"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let signRange = Range(m.range(at: 1), in: s),
              let hRange = Range(m.range(at: 2), in: s),
              let mRange = Range(m.range(at: 3), in: s),
              let h = Int(s[hRange]), let minVal = Int(s[mRange]) else {
            return nil
        }
        let sign = s[signRange] == "-" ? -1 : 1
        return sign * (h * 3600 + minVal * 60)
    }

    /// 精确解析 EXIF / QuickTime 时间字符串为 Unix UTC 秒数（保留前导零亚秒精度与显式时区偏移）
    public static func parseCaptureTimestamp(
        _ rawDate: String,
        subSecRaw: Any? = nil,
        explicitOffsetSeconds: Int? = nil,
        defaultOffsetSeconds: Int = TimeZone.current.secondsFromGMT(),
        assumeUTC: Bool = false
    ) -> Double? {
        var trimmed = rawDate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("0000") else { return nil }

        // 1. 提取尾随显式时区（Z 或 ±HH:MM / ±HHMM）
        var tzOffset = explicitOffsetSeconds
        if trimmed.hasSuffix("Z") || trimmed.hasSuffix("z") {
            tzOffset = 0
            trimmed.removeLast()
        } else if let embeddedOffset = parseTimezoneOffsetSeconds(trimmed) {
            tzOffset = embeddedOffset
            if let regex = try? NSRegularExpression(pattern: #"[+-]\d{1,2}:?\d{2}$"#),
               let m = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
               let r = Range(m.range, in: trimmed) {
                trimmed.removeSubrange(r)
            }
        }
        trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)

        // 2. 分离小数亚秒（严格按小数位解析，".008" -> 0.008，绝不丢失前导零）
        var frac = 0.0
        var base = trimmed
        if let dotIdx = trimmed.firstIndex(of: ".") {
            base = String(trimmed[..<dotIdx])
            let fracStr = String(trimmed[trimmed.index(after: dotIdx)...])
                .prefix(while: { $0.isNumber })
            if !fracStr.isEmpty, let parsedFrac = Double("0.\(fracStr)") {
                frac = parsedFrac
            }
        } else if let subSecRaw {
            let subStr: String
            if let s = subSecRaw as? String {
                subStr = s
            } else if let n = subSecRaw as? NSNumber {
                subStr = n.stringValue
            } else {
                subStr = ""
            }
            let digits = subStr.filter(\.isNumber)
            if !digits.isEmpty, let parsedFrac = Double("0.\(digits)") {
                frac = parsedFrac
            }
        }

        // 3. 兼容 "YYYY:MM:DD HH:MM:SS" 与 ISO "YYYY-MM-DDTHH:MM:SS"
        let normalized = base
            .replacingOccurrences(of: "T", with: " ")
            .replacingOccurrences(of: "-", with: ":")
        let parts = normalized.split(separator: " ")
        guard parts.count == 2 else { return nil }
        let dParts = parts[0].split(separator: ":").compactMap { Int($0) }
        let tParts = parts[1].split(separator: ":").compactMap { Int($0) }
        guard dParts.count == 3, tParts.count >= 2 else { return nil }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.year = dParts[0]
        comps.month = dParts[1]
        comps.day = dParts[2]
        comps.hour = tParts[0]
        comps.minute = tParts[1]
        comps.second = tParts.count >= 3 ? tParts[2] : 0
        guard let wallAsUTC = cal.date(from: comps) else { return nil }

        let effectiveOffset = assumeUTC ? 0 : (tzOffset ?? defaultOffsetSeconds)
        return wallAsUTC.timeIntervalSince1970 - Double(effectiveOffset) + frac
    }

    /// 批量提取精确拍摄时刻与文件大小，并按 `(utcEpoch ASC, 自然文件名 ASC)` 严格升序返回
    public static func extractCaptureInfos(_ files: [URL], exifPool: ExifToolPool) -> [CaptureInfo] {
        guard !files.isEmpty else { return [] }
        let tags = [
            "Composite:SubSecDateTimeOriginal",
            "DateTimeOriginal",
            "SubSecTimeOriginal",
            "OffsetTimeOriginal",
            "OffsetTimeDigitized",
            "OffsetTime",
            "CreateDate",
            "XMP-photoshop:DateCreated",
            "XMP-xmp:CreateDate",
            "Keys:CreationDate",
            "UserData:DateTimeOriginal",
            "QuickTime:CreateDate",
            "ModifyDate",
        ]
        let meta = (try? exifPool.readTags(files: files, tags: tags)) ?? [:]
        let defaultTZ = TimeZone.current.secondsFromGMT()

        let infos: [CaptureInfo] = files.map { url in
            let rec = meta[url.path] ?? [:]
            let ext = url.pathExtension.lowercased()
            let isVideo = videoExtensions.contains(ext)
            let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0

            let (epoch, source) = resolveCaptureEpoch(record: rec, isVideo: isVideo, url: url, defaultTZ: defaultTZ)
            return CaptureInfo(
                url: url,
                filename: url.lastPathComponent,
                fileSize: fileSize,
                utcEpoch: epoch,
                isVideo: isVideo,
                timeSource: source
            )
        }

        return infos.sorted { a, b in
            if abs(a.utcEpoch - b.utcEpoch) > 1e-6 {
                return a.utcEpoch < b.utcEpoch
            }
            return a.filename.localizedStandardCompare(b.filename) == .orderedAscending
        }
    }

    private static func resolveCaptureEpoch(
        record rec: [String: Any],
        isVideo: Bool,
        url: URL,
        defaultTZ: Int
    ) -> (Double, String) {
        if isVideo {
            if let keysCD = rec["Keys:CreationDate"] as? String ?? rec["UserData:DateTimeOriginal"] as? String,
               let ts = parseCaptureTimestamp(keysCD, defaultOffsetSeconds: defaultTZ, assumeUTC: false) {
                return (ts, "Keys:CreationDate")
            }
            if let qtCD = rec["QuickTime:CreateDate"] as? String,
               let ts = parseCaptureTimestamp(qtCD, defaultOffsetSeconds: 0, assumeUTC: true) {
                return (ts, "QuickTime:CreateDate(UTC)")
            }
        } else {
            let explicitTZ = parseTimezoneOffsetSeconds(rec["ExifIFD:OffsetTimeOriginal"] as? String)
                ?? parseTimezoneOffsetSeconds(rec["XMP-xmp:CreateDate"] as? String)
                ?? parseTimezoneOffsetSeconds(rec["XMP-photoshop:DateCreated"] as? String)
                ?? parseTimezoneOffsetSeconds(rec["ExifIFD:OffsetTimeDigitized"] as? String)
                ?? parseTimezoneOffsetSeconds(rec["ExifIFD:OffsetTime"] as? String)

            // Composite:SubSecDateTimeOriginal 完整保留前导零亚秒与时区偏移（即使 exiftool 带 -n）
            if let subSecDTO = rec["Composite:SubSecDateTimeOriginal"] as? String,
               let ts = parseCaptureTimestamp(subSecDTO, explicitOffsetSeconds: explicitTZ, defaultOffsetSeconds: defaultTZ) {
                return (ts, "Composite:SubSecDateTimeOriginal")
            }

            let rawPhotoDT = (rec["ExifIFD:DateTimeOriginal"] as? String)
                ?? (rec["ExifIFD:CreateDate"] as? String)
                ?? (rec["XMP-photoshop:DateCreated"] as? String)
                ?? (rec["XMP-xmp:CreateDate"] as? String)
                ?? (rec["IFD0:ModifyDate"] as? String)
            if let rawPhotoDT,
               let ts = parseCaptureTimestamp(
                   rawPhotoDT,
                   subSecRaw: rec["ExifIFD:SubSecTimeOriginal"],
                   explicitOffsetSeconds: explicitTZ,
                   defaultOffsetSeconds: defaultTZ
               ) {
                return (ts, "ExifIFD:DateTimeOriginal")
            }
        }

        // 最后回退到文件修改时间
        let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970
            ?? Date.distantFuture.timeIntervalSince1970
        return (mtime, "FileMTime")
    }

    /// 按精确拍摄时刻（含亚秒与视频 UTC 时区校准，平局按自然文件名）从旧到新严格排序
    public static func sortChronologically(_ files: [URL], exifPool: ExifToolPool) -> [URL] {
        guard files.count > 1 else { return files }
        return extractCaptureInfos(files, exifPool: exifPool).map(\.url)
    }

    // MARK: - 原生预览单批次严格顺序导入 + 导后双层顺序自检

    /// 执行单批次原生预览顺序导入（创建唯一 ZIMPORTSESSION），严格保序归入 `imports/YYYYMMDD-场次`，并执行强制导后顺序自检
    public static func importBatch(
        files: [URL],
        shootName: String,
        autoAddToImportsAlbum: Bool,
        exifPool: ExifToolPool,
        progress: @escaping (Int, Int, String) -> Void
    ) async throws -> ImportReceipt {
        guard !files.isEmpty else {
            throw LucidaError("没有可导入苹果「照片」的文件。")
        }

        // 1. 精确解析拍摄时间并按正序生成预期清单
        progress(0, files.count, "正在解析 \(files.count) 项精确拍摄时刻并预排序…")
        let orderedInfos = extractCaptureInfos(files, exifPool: exifPool)

        // 2. 检查原生相册助手权限
        try verifyHelperAccess()

        // 3. 导前只读快照 Photos.sqlite 活跃导入批次
        let dbURL = try activePhotosDatabase()
        let baselineSessions = try snapshotImportSessions(dbURL: dbURL)

        // 4. 在非符号链接目录创建无痕暂存文件夹（APFS 硬链接零拷贝 / 跨卷拷贝）
        let stagingBase = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Lucida/import-staging", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingBase, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let jobID = UUID().uuidString.lowercased()
        let jobRoot = stagingBase.appendingPathComponent(jobID, isDirectory: true)
        let folderLabel = sanitizeStagingFolderName(shootName.isEmpty ? "Lucida-\(jobID.prefix(8))" : "Lucida-\(shootName)")
        let stagingDir = jobRoot.appendingPathComponent(folderLabel, isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: jobRoot) }

        var usedNames = Set<String>()
        for info in orderedInfos {
            let lower = info.filename.lowercased()
            guard usedNames.insert(lower).inserted else {
                throw LucidaError("待导入批次中存在重名文件：\(info.filename)")
            }
            let dst = stagingDir.appendingPathComponent(info.filename)
            let linked = info.url.path.withCString { srcPtr in
                dst.path.withCString { dstPtr in
                    Darwin.link(srcPtr, dstPtr) == 0
                }
            }
            if !linked {
                try FileManager.default.copyItem(at: info.url, to: dst)
            }
        }

        // 5. 调用 LucidaPhotosHelper 通过「照片」原生文件夹导入预览提交本批（天然按拍摄时间严格升序写 ZADDEDDATE）
        progress(0, orderedInfos.count, "正在通过「照片」原生导入预览顺序提交 \(orderedInfos.count) 项…")
        let submittedAt = Date()
        try submitViaNativeHelper(stagingDir: stagingDir, count: orderedInfos.count)

        // 6. 轮询 Photos.sqlite 等待本批全部资产落盘稳定
        let (sessionPK, dbAssets) = try await waitForSessionSettled(
            dbURL: dbURL,
            baselineSessions: baselineSessions,
            expectedCount: orderedInfos.count,
            progress: progress
        )

        // 7. 按 orderedInfos 精确顺序映射出 orderedUUIDs / orderedLocalIDs（用于严格保序归入相簿）
        let orderedUUIDs = pairExpectedOrderUUIDs(expected: orderedInfos, dbAssets: dbAssets)
        let orderedLocalIDs = orderedUUIDs.map { "\($0)/L0/001" }

        // 8. 严格按 orderedLocalIDs 顺序归入 `imports/YYYYMMDD-场次` 相簿
        var albumPlaced = false
        if autoAddToImportsAlbum && !shootName.isEmpty {
            progress(orderedInfos.count, orderedInfos.count, "正在严格保序归入 imports/\(shootName) 相簿…")
            albumPlaced = try await placeIntoImportsAlbum(orderedLocalIDs: orderedLocalIDs, albumName: shootName)
        }

        // 9. 导后强制双层顺序自检（独立重读 Photos.sqlite + PhotoKit 相簿序列）
        progress(orderedInfos.count, orderedInfos.count, "正在执行导后双层顺序自检…")
        let verification = try await verifyPostImportOrder(
            dbURL: dbURL,
            baselineSessions: baselineSessions,
            expectedItems: orderedInfos,
            expectedSessionPK: sessionPK,
            albumName: albumPlaced ? shootName : nil,
            orderedLocalIDs: orderedLocalIDs
        )

        guard verification.allOrdered else {
            let detail = verification.inversionDetails.prefix(5).joined(separator: "；")
            throw LucidaError("导后顺序自检未通过（批次倒序 \(verification.sessionInversions) 处，相簿倒序 \(verification.albumInversions) 处）：\(detail)")
        }

        return ImportReceipt(
            count: orderedInfos.count,
            assetLocalIDs: orderedLocalIDs,
            assetUUIDs: orderedUUIDs,
            albumName: autoAddToImportsAlbum ? shootName : nil,
            albumPlaced: albumPlaced,
            submittedAt: submittedAt,
            verification: verification
        )
    }

    private static func sanitizeStagingFolderName(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Lucida-Import" : cleaned
    }

    // MARK: - 原生相册助手调用

    private struct HelperReceipt: Decodable {
        let ok: Bool
        let nonce: String
        let `protocol`: String
        let error: String
        let submitted: Bool
        let version: String
        let axTrusted: Bool?
        let postEventAccess: Bool?
    }

    /// 校验原生相册助手已安装且具备辅助功能与按键权限
    public static func verifyHelperAccess() throws {
        let app = helperAppURL
        guard FileManager.default.fileExists(atPath: app.path) else {
            throw LucidaError("缺少原生相册顺序导入助手：\(app.path)。请重新运行 Lucida 构建安装。")
        }
        let receipt = try runHelperRequest(mode: "check-access", stagingDir: nil, count: nil, library: "personal", timeout: 30)
        guard receipt.ok, receipt.axTrusted == true, receipt.postEventAccess == true else {
            throw LucidaError("原生相册顺序导入助手缺少辅助功能权限：\(receipt.error)。请在「系统设置 → 隐私与安全性 → 辅助功能」中允许 Lucida Photos Helper。")
        }
    }

    /// 仅当助手明确证明 `submitted == false`（未点击导入按钮）时安全重试瞬时 UI 繁忙
    private static func submitViaNativeHelper(stagingDir: URL, count: Int) throws {
        var lastError = ""
        for attempt in 1...3 {
            let receipt = try runHelperRequest(
                mode: "import",
                stagingDir: stagingDir,
                count: count,
                library: "personal",
                timeout: 720
            )
            if receipt.ok && receipt.submitted && receipt.protocol == "PHOTO_FINISH_SUBMITTED" {
                return
            }
            lastError = receipt.error.isEmpty ? "原生相册助手未能提交导入" : receipt.error
            if receipt.submitted == false && lastError.contains("PHOTO_FINISH_NOT_SUBMITTED") && attempt < 3 {
                Thread.sleep(forTimeInterval: Double(attempt) * 2.5)
                continue
            }
            throw LucidaError(lastError)
        }
        throw LucidaError(lastError)
    }

    private static func runHelperRequest(
        mode: String,
        stagingDir: URL?,
        count: Int?,
        library: String,
        timeout: TimeInterval
    ) throws -> HelperReceipt {
        let reqRoot = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Lucida/helper-requests", isDirectory: true)
        try FileManager.default.createDirectory(at: reqRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let runDir = reqRoot.appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: runDir) }

        let nonce = UUID().uuidString.lowercased()
        let reqURL = runDir.appendingPathComponent("request.json")
        let resURL = runDir.appendingPathComponent("result.json")

        var payload: [String: Any] = [
            "mode": mode,
            "resultPath": resURL.path,
            "nonce": nonce,
            "library": library,
        ]
        if let stagingDir { payload["staging"] = stagingDir.path }
        if let count { payload["count"] = count }
        let reqData = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        try reqData.write(to: reqURL, options: .atomic)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = [
            "-g", "-j", "-n", "-W",
            "-a", helperAppURL.path,
            "--args", "--request", reqURL.path,
        ]
        let errPipe = Pipe()
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = errPipe
        try proc.run()

        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.1)
        }
        if proc.isRunning {
            proc.terminate()
            throw LucidaError("调用原生相册助手超时（\(Int(timeout)) 秒）。")
        }
        proc.waitUntilExit()

        guard FileManager.default.fileExists(atPath: resURL.path),
              let resData = try? Data(contentsOf: resURL),
              let receipt = try? JSONDecoder().decode(HelperReceipt.self, from: resData),
              receipt.nonce == nonce else {
            let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw LucidaError("原生相册助手未返回有效回执：\(errText.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return receipt
    }

    // MARK: - Photos.sqlite 只读快照、落盘等待与顺序自检

    private static func openReadOnlySQLite(at dbURL: URL) throws -> OpaquePointer {
        var db: OpaquePointer?
        // 必须使用 mode=ro（绝不可用 immutable=1），确保实时读取 Photos.sqlite-wal 最新提交帧
        let uri = "file:\(dbURL.path)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let handle = db else {
            throw LucidaError("无法只读打开 Photos.sqlite：\(dbURL.path)")
        }
        sqlite3_busy_timeout(handle, 5000)
        return handle
    }

    /// 只读快照当前全部非空活跃导入批次（ZIMPORTSESSION Z_PK -> 活跃资产数）
    public static func snapshotImportSessions(dbURL: URL) throws -> [Int64: Int] {
        let handle = try openReadOnlySQLite(at: dbURL)
        defer { sqlite3_close(handle) }
        let sql = """
        SELECT g.Z_PK, COUNT(a.Z_PK)
        FROM ZGENERICALBUM g
        JOIN ZASSET a ON a.ZIMPORTSESSION = g.Z_PK
        WHERE g.ZKIND = 1506 AND g.ZTRASHEDSTATE = 0 AND a.ZTRASHEDSTATE = 0
        GROUP BY g.Z_PK
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
            throw LucidaError("查询 Photos.sqlite 导入批次快照失败")
        }
        defer { sqlite3_finalize(s) }
        var map: [Int64: Int] = [:]
        while sqlite3_step(s) == SQLITE_ROW {
            let pk = sqlite3_column_int64(s, 0)
            let cnt = Int(sqlite3_column_int64(s, 1))
            map[pk] = cnt
        }
        return map
    }

    /// 读取指定导入批次内全部活跃资产（严格按苹果「导入项目」展示顺序 `ZADDEDDATE ASC, Z_PK ASC` 返回）
    public static func fetchSessionAssets(dbURL: URL, sessionPK: Int64) throws -> [SessionAssetRow] {
        let handle = try openReadOnlySQLite(at: dbURL)
        defer { sqlite3_close(handle) }
        let sql = """
        SELECT a.Z_PK,
               a.ZUUID,
               COALESCE(aa.ZORIGINALFILENAME, ''),
               COALESCE(aa.ZORIGINALFILESIZE, 0),
               a.ZDATECREATED,
               a.ZADDEDDATE,
               COALESCE(a.ZWIDTH, 0),
               COALESCE(a.ZHEIGHT, 0),
               a.ZIMPORTSESSION
        FROM ZASSET a
        LEFT JOIN ZADDITIONALASSETATTRIBUTES aa ON a.ZADDITIONALATTRIBUTES = aa.Z_PK
        WHERE a.ZIMPORTSESSION = ? AND a.ZTRASHEDSTATE = 0
        ORDER BY a.ZADDEDDATE ASC, a.Z_PK ASC
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else {
            throw LucidaError("查询 Photos.sqlite 导入批次资产失败")
        }
        defer { sqlite3_finalize(s) }
        sqlite3_bind_int64(s, 1, sessionPK)

        var rows: [SessionAssetRow] = []
        while sqlite3_step(s) == SQLITE_ROW {
            let pk = sqlite3_column_int64(s, 0)
            let uuid = sqlite3_column_text(s, 1).map { String(cString: $0) } ?? ""
            let origName = sqlite3_column_text(s, 2).map { String(cString: $0) } ?? ""
            let origSize = sqlite3_column_int64(s, 3)
            let dc: Double? = sqlite3_column_type(s, 4) == SQLITE_NULL ? nil : sqlite3_column_double(s, 4)
            let ad: Double? = sqlite3_column_type(s, 5) == SQLITE_NULL ? nil : sqlite3_column_double(s, 5)
            let width = Int(sqlite3_column_int64(s, 6))
            let height = Int(sqlite3_column_int64(s, 7))
            let sess = sqlite3_column_int64(s, 8)
            rows.append(SessionAssetRow(
                assetPK: pk,
                uuid: uuid,
                origFilename: origName,
                origFileSize: origSize,
                dateCreated: dc,
                addedDate: ad,
                width: width,
                height: height,
                sessionPK: sess
            ))
        }
        return rows
    }

    private static func waitForSessionSettled(
        dbURL: URL,
        baselineSessions: [Int64: Int],
        expectedCount: Int,
        progress: @escaping (Int, Int, String) -> Void
    ) async throws -> (Int64, [SessionAssetRow]) {
        let deadline = Date().addingTimeInterval(180)
        var lastReported = -1

        while Date() < deadline {
            let current = try snapshotImportSessions(dbURL: dbURL)
            let newPKs = current.keys.filter { baselineSessions[$0] == nil }.sorted()
            let newTotal = newPKs.reduce(0) { $0 + (current[$1] ?? 0) }
            if newTotal != lastReported {
                lastReported = newTotal
                progress(min(newTotal, expectedCount), expectedCount, "正在顺序写入图库 \(min(newTotal, expectedCount))/\(expectedCount) 项…")
            }

            if newPKs.count == 1, let pk = newPKs.first, newTotal >= expectedCount {
                let rows = try fetchSessionAssets(dbURL: dbURL, sessionPK: pk)
                let allReady = rows.count >= expectedCount && rows.allSatisfy {
                    !$0.uuid.isEmpty && !$0.origFilename.isEmpty && $0.addedDate != nil && $0.width > 0 && $0.height > 0
                }
                if allReady {
                    // 额外等待 0.6s 确认 WAL 帧彻底稳定
                    try await Task.sleep(nanoseconds: 600_000_000)
                    let finalRows = try fetchSessionAssets(dbURL: dbURL, sessionPK: pk)
                    return (pk, finalRows)
                }
            } else if newPKs.count > 1 && newTotal >= expectedCount {
                throw LucidaError("本批导入被拆分为 \(newPKs.count) 个独立导入批次（PK=\(newPKs)），已触发顺序门禁拦截。")
            }
            try await Task.sleep(nanoseconds: 350_000_000)
        }
        throw LucidaError("等待本批 \(expectedCount) 项落盘 Photos.sqlite 超时（已落盘 \(max(0, lastReported)) 项）。")
    }

    /// 按 expected 顺序配对出每个预期文件对应的已入库资产 UUID
    private static func pairExpectedOrderUUIDs(expected: [CaptureInfo], dbAssets: [SessionAssetRow]) -> [String] {
        var buckets: [String: [SessionAssetRow]] = [:]
        for row in dbAssets {
            let key = "\(row.origFilename.lowercased())|\(row.origFileSize)"
            buckets[key, default: []].append(row)
        }
        var fallbackByName: [String: [SessionAssetRow]] = [:]
        for row in dbAssets {
            fallbackByName[row.origFilename.lowercased(), default: []].append(row)
        }

        var usedUUIDs = Set<String>()
        var result: [String] = []
        result.reserveCapacity(expected.count)
        for item in expected {
            let key = "\(item.filename.lowercased())|\(item.fileSize)"
            if var list = buckets[key], !list.isEmpty {
                let hit = list.removeFirst()
                buckets[key] = list
                if usedUUIDs.insert(hit.uuid).inserted {
                    result.append(hit.uuid)
                    continue
                }
            }
            let nameKey = item.filename.lowercased()
            if var list = fallbackByName[nameKey] {
                while !list.isEmpty {
                    let hit = list.removeFirst()
                    if usedUUIDs.insert(hit.uuid).inserted {
                        result.append(hit.uuid)
                        break
                    }
                }
                fallbackByName[nameKey] = list
            }
        }
        // 兜底补齐未命中项
        for row in dbAssets where usedUUIDs.insert(row.uuid).inserted {
            result.append(row.uuid)
        }
        return result
    }

    /// 纯 SQLite 批次独立性与 `ZADDEDDATE ASC, Z_PK ASC` 顺序核验（可直接由单元测试与生产流水线复用）
    public static func verifySessionOrderInDatabase(
        dbURL: URL,
        baselineSessions: [Int64: Int],
        expectedItems: [CaptureInfo],
        explicitSessionPK: Int64? = nil
    ) throws -> OrderVerification {
        let currentSessions = try snapshotImportSessions(dbURL: dbURL)
        var details: [String] = []

        // 1. 核验是否粘连已有旧批次
        for (pk, oldCount) in baselineSessions {
            if let newCount = currentSessions[pk], newCount != oldCount {
                details.append("粘连已有导入批次 PK=\(pk)（原 \(oldCount) 项变为 \(newCount) 项）")
            }
        }

        let targetPK: Int64
        if let explicit = explicitSessionPK {
            let newPKs = currentSessions.keys.filter { baselineSessions[$0] == nil }.sorted()
            if !newPKs.isEmpty && newPKs != [explicit] {
                details.append("新增导入批次数异常：\(newPKs)")
            }
            targetPK = explicit
        } else {
            let newPKs = currentSessions.keys.filter { baselineSessions[$0] == nil }.sorted()
            guard newPKs.count == 1, let onlyPK = newPKs.first else {
                return OrderVerification(
                    allOrdered: false,
                    sessionPK: newPKs.first ?? -1,
                    totalCount: expectedItems.count,
                    sessionInversions: max(1, expectedItems.count),
                    exactPositionalMatches: 0,
                    albumVerified: false,
                    albumInversions: 0,
                    firstFilename: expectedItems.first?.filename ?? "",
                    lastFilename: expectedItems.last?.filename ?? "",
                    inversionDetails: details + ["新增导入批次数量必须为 1，实际为 \(newPKs.count)（\(newPKs)）"],
                    summaryText: "导后核验失败：批次数量异常（\(newPKs.count)）"
                )
            }
            targetPK = onlyPK
        }

        let dbAssets = try fetchSessionAssets(dbURL: dbURL, sessionPK: targetPK)

        // 2. 核验数量与文件签名多重集 100% 一致
        guard dbAssets.count == expectedItems.count else {
            return OrderVerification(
                allOrdered: false,
                sessionPK: targetPK,
                totalCount: expectedItems.count,
                sessionInversions: max(1, abs(dbAssets.count - expectedItems.count)),
                exactPositionalMatches: 0,
                albumVerified: false,
                albumInversions: 0,
                firstFilename: expectedItems.first?.filename ?? "",
                lastFilename: expectedItems.last?.filename ?? "",
                inversionDetails: details + ["入库数量不符：数据库 \(dbAssets.count) 项 vs 预期 \(expectedItems.count) 项"],
                summaryText: "导后核验失败：入库数量不符（\(dbAssets.count)/\(expectedItems.count)）"
            )
        }

        // 将每个 expectedItem 附带预期序号 1..N 装入签名桶
        var buckets: [String: [(Int, CaptureInfo)]] = [:]
        for (idx, item) in expectedItems.enumerated() {
            let key = "\(item.filename.lowercased())|\(item.fileSize)"
            buckets[key, default: []].append((idx + 1, item))
        }
        var fallbackBuckets: [String: [(Int, CaptureInfo)]] = [:]
        for (idx, item) in expectedItems.enumerated() {
            fallbackBuckets[item.filename.lowercased(), default: []].append((idx + 1, item))
        }

        var paired: [(pos: Int, db: SessionAssetRow, expIdx: Int, exp: CaptureInfo)] = []
        var usedExpIndices = Set<Int>()
        for (posIdx, row) in dbAssets.enumerated() {
            let key = "\(row.origFilename.lowercased())|\(row.origFileSize)"
            var matched: (Int, CaptureInfo)?
            if var list = buckets[key] {
                while !list.isEmpty {
                    let cand = list.removeFirst()
                    if usedExpIndices.insert(cand.0).inserted {
                        matched = cand
                        break
                    }
                }
                buckets[key] = list
            }
            if matched == nil, var list = fallbackBuckets[row.origFilename.lowercased()] {
                while !list.isEmpty {
                    let cand = list.removeFirst()
                    if usedExpIndices.insert(cand.0).inserted {
                        matched = cand
                        break
                    }
                }
                fallbackBuckets[row.origFilename.lowercased()] = list
            }
            guard let hit = matched else {
                details.append("未知入库文件：\(row.origFilename)（\(row.origFileSize) B）")
                continue
            }
            paired.append((posIdx + 1, row, hit.0, hit.1))
        }

        // 3. 核验 `ZADDEDDATE ASC, Z_PK ASC` 顺序（0 倒序）
        var inversions = 0
        var exactMatches = 0
        for entry in paired where entry.pos == entry.expIdx {
            exactMatches += 1
        }
        for i in 0..<max(0, paired.count - 1) {
            let cur = paired[i]
            let nxt = paired[i + 1]
            let timeInverted = cur.exp.utcEpoch > nxt.exp.utcEpoch + 0.001
            let tieOrderInverted = abs(cur.exp.utcEpoch - nxt.exp.utcEpoch) <= 0.001 && cur.expIdx > nxt.expIdx
            let dbDateInverted: Bool = {
                if let d1 = cur.db.dateCreated, let d2 = nxt.db.dateCreated {
                    return d1 > d2 + 1.0
                }
                return false
            }()
            if timeInverted || tieOrderInverted || dbDateInverted {
                inversions += 1
                details.append("第 \(cur.pos) 位 \(cur.db.origFilename) 排在第 \(nxt.pos) 位 \(nxt.db.origFilename) 之前")
            }
        }

        let firstName = dbAssets.first?.origFilename ?? expectedItems.first?.filename ?? ""
        let lastName = dbAssets.last?.origFilename ?? expectedItems.last?.filename ?? ""
        let ok = details.isEmpty && inversions == 0 && paired.count == expectedItems.count
        let summary = ok
            ? "已顺序入库 \(expectedItems.count) 项 · 顺序自检通过（0 倒序，\(shortStem(firstName)) → \(shortStem(lastName))）"
            : "导后顺序自检异常（倒序 \(inversions) 处）"

        return OrderVerification(
            allOrdered: ok,
            sessionPK: targetPK,
            totalCount: expectedItems.count,
            sessionInversions: inversions,
            exactPositionalMatches: exactMatches,
            albumVerified: false,
            albumInversions: 0,
            firstFilename: firstName,
            lastFilename: lastName,
            inversionDetails: details,
            summaryText: summary
        )
    }

    /// 只读核验 `Photos.sqlite` 中指定自定义相簿的 `Z_FOK_*` 资产顺序（动态兼容不同 macOS 版本的 `Z_XXASSETS` 连接表）
    public static func verifyAlbumOrderInDatabase(
        dbURL: URL,
        albumTitle: String,
        expectedOrderedUUIDs: [String]
    ) throws -> (found: Int, inversions: Int, details: [String]) {
        let handle = try openReadOnlySQLite(at: dbURL)
        defer { sqlite3_close(handle) }

        // 1. 动态探测相簿-资产连接表（如 Z_34ASSETS / Z_28ASSETS）
        var joinTable: String?
        var albumCol: String?
        var assetCol: String?
        var fokCol: String?
        do {
            var stmt: OpaquePointer?
            let q = "SELECT name FROM sqlite_master WHERE type='table' AND name GLOB 'Z_[0-9]*ASSETS'"
            if sqlite3_prepare_v2(handle, q, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                defer { sqlite3_finalize(s) }
                while sqlite3_step(s) == SQLITE_ROW {
                    guard let cName = sqlite3_column_text(s, 0) else { continue }
                    let tname = String(cString: cName)
                    var cols: [String] = []
                    var pStmt: OpaquePointer?
                    if sqlite3_prepare_v2(handle, "PRAGMA table_info(\(tname))", -1, &pStmt, nil) == SQLITE_OK, let ps = pStmt {
                        while sqlite3_step(ps) == SQLITE_ROW {
                            if let colC = sqlite3_column_text(ps, 1) { cols.append(String(cString: colC)) }
                        }
                        sqlite3_finalize(ps)
                    }
                    if let alb = cols.first(where: { $0.hasSuffix("ALBUMS") }),
                       let ast = cols.first(where: { $0.hasSuffix("ASSETS") && !$0.hasPrefix("Z_FOK_") }),
                       let fok = cols.first(where: { $0.hasPrefix("Z_FOK_") && $0.hasSuffix("ASSETS") }) {
                        joinTable = tname
                        albumCol = alb
                        assetCol = ast
                        fokCol = fok
                        break
                    }
                }
            }
        }
        guard let t = joinTable, let ac = albumCol, let sc = assetCol, let fc = fokCol else {
            return (0, 0, [])
        }

        // 2. 定位该相簿在 imports 文件夹下的 Z_PK
        var albumPK: Int64?
        do {
            let sql = """
            SELECT c.Z_PK
            FROM ZGENERICALBUM c
            JOIN ZGENERICALBUM p ON c.ZPARENTFOLDER = p.Z_PK
            WHERE c.ZKIND = 2 AND c.ZTRASHEDSTATE = 0 AND c.ZTITLE = ?
              AND p.ZTRASHEDSTATE = 0 AND p.ZTITLE = 'imports'
            ORDER BY c.Z_PK DESC LIMIT 1
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                defer { sqlite3_finalize(s) }
                sqlite3_bind_text(s, 1, (albumTitle as NSString).utf8String, -1, nil)
                if sqlite3_step(s) == SQLITE_ROW {
                    albumPK = sqlite3_column_int64(s, 0)
                }
            }
        }
        guard let targetAlbPK = albumPK else {
            return (0, 1, ["未在 Photos.sqlite 中找到 imports/\(albumTitle) 相簿"])
        }

        // 3. 按 Z_FOK_* 升序读取相簿内全部活跃资产 UUID
        var albumUUIDs: [String] = []
        do {
            let sql = """
            SELECT a.ZUUID
            FROM \(t) j
            JOIN ZASSET a ON a.Z_PK = j.\(sc)
            WHERE j.\(ac) = ? AND a.ZTRASHEDSTATE = 0
            ORDER BY j.\(fc) ASC, a.Z_PK ASC
            """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt {
                defer { sqlite3_finalize(s) }
                sqlite3_bind_int64(s, 1, targetAlbPK)
                while sqlite3_step(s) == SQLITE_ROW {
                    if let u = sqlite3_column_text(s, 0) {
                        albumUUIDs.append(String(cString: u))
                    }
                }
            }
        }

        return checkSubsequenceOrder(actualUUIDs: albumUUIDs, expectedOrderedUUIDs: expectedOrderedUUIDs, scopeLabel: "相簿 imports/\(albumTitle)")
    }

    /// 检验本批 expectedOrderedUUIDs 在目标序列中是否全部存在且相对顺序 0 倒置
    public static func checkSubsequenceOrder(
        actualUUIDs: [String],
        expectedOrderedUUIDs: [String],
        scopeLabel: String
    ) -> (found: Int, inversions: Int, details: [String]) {
        var posByUUID: [String: Int] = [:]
        for (idx, u) in actualUUIDs.enumerated() {
            posByUUID[u] = idx
        }
        var missing = 0
        var positions: [(expIdx: Int, actualPos: Int, uuid: String)] = []
        for (idx, u) in expectedOrderedUUIDs.enumerated() {
            if let p = posByUUID[u] {
                positions.append((idx + 1, p, u))
            } else {
                missing += 1
            }
        }
        var details: [String] = []
        if missing > 0 {
            details.append("\(scopeLabel) 缺少 \(missing)/\(expectedOrderedUUIDs.count) 项资产")
        }
        var inversions = 0
        for i in 0..<max(0, positions.count - 1) {
            if positions[i].actualPos > positions[i + 1].actualPos {
                inversions += 1
                details.append("\(scopeLabel) 内部倒序：预期第 \(positions[i].expIdx) 项排在了第 \(positions[i + 1].expIdx) 项之后")
            }
        }
        return (positions.count, inversions + missing, details)
    }

    /// 完整导后双层顺序自检（SQLite 导入批次 + PhotoKit/SQLite 相簿顺序）
    private static func verifyPostImportOrder(
        dbURL: URL,
        baselineSessions: [Int64: Int],
        expectedItems: [CaptureInfo],
        expectedSessionPK: Int64,
        albumName: String?,
        orderedLocalIDs: [String]
    ) async throws -> OrderVerification {
        let base = try verifySessionOrderInDatabase(
            dbURL: dbURL,
            baselineSessions: baselineSessions,
            expectedItems: expectedItems,
            explicitSessionPK: expectedSessionPK
        )
        var allDetails = base.inversionDetails
        var albumVerified = false
        var albumInversions = 0

        if let albumName, !albumName.isEmpty {
            let expectedUUIDs = orderedLocalIDs.map { $0.components(separatedBy: "/").first ?? $0 }
            // 给 PhotoKit/photolibraryd 0.3s 同步 Z_34ASSETS
            try? await Task.sleep(nanoseconds: 300_000_000)

            // 层 1: PhotoKit 读回相簿顺序
            if let album = findImportsAlbum(named: albumName) {
                let fetched = PHAsset.fetchAssets(in: album, options: nil)
                var pkUUIDs: [String] = []
                pkUUIDs.reserveCapacity(fetched.count)
                fetched.enumerateObjects { asset, _, _ in
                    pkUUIDs.append(asset.localIdentifier.components(separatedBy: "/").first ?? asset.localIdentifier)
                }
                let pkCheck = checkSubsequenceOrder(
                    actualUUIDs: pkUUIDs,
                    expectedOrderedUUIDs: expectedUUIDs,
                    scopeLabel: "PhotoKit 相簿 imports/\(albumName)"
                )
                albumVerified = true
                albumInversions += pkCheck.inversions
                allDetails.append(contentsOf: pkCheck.details)
            }

            // 层 2: SQLite 只读交叉复核相簿 Z_FOK_* 顺序
            if let dbAlbCheck = try? verifyAlbumOrderInDatabase(
                dbURL: dbURL,
                albumTitle: albumName,
                expectedOrderedUUIDs: expectedUUIDs
            ), dbAlbCheck.found > 0 || !dbAlbCheck.details.isEmpty {
                albumVerified = true
                if dbAlbCheck.inversions > 0 && albumInversions == 0 {
                    albumInversions += dbAlbCheck.inversions
                    allDetails.append(contentsOf: dbAlbCheck.details)
                }
            }
        }

        let allOK = base.allOrdered && albumInversions == 0 && allDetails.isEmpty
        let rangeNote = "\(shortStem(base.firstFilename)) → \(shortStem(base.lastFilename))"
        let summaryText: String
        if allOK {
            if let albumName, albumVerified {
                summaryText = "已顺序入库 \(base.totalCount) 项 · 顺序自检通过（批次与 imports/\(albumName) 均 0 倒序，\(rangeNote)）"
            } else {
                summaryText = "已顺序入库 \(base.totalCount) 项 · 顺序自检通过（0 倒序，\(rangeNote)）"
            }
        } else {
            summaryText = "导后顺序自检未通过（批次倒序 \(base.sessionInversions) 处，相簿倒序 \(albumInversions) 处）"
        }

        return OrderVerification(
            allOrdered: allOK,
            sessionPK: base.sessionPK,
            totalCount: base.totalCount,
            sessionInversions: base.sessionInversions,
            exactPositionalMatches: base.exactPositionalMatches,
            albumVerified: albumVerified,
            albumInversions: albumInversions,
            firstFilename: base.firstFilename,
            lastFilename: base.lastFilename,
            inversionDetails: allDetails,
            summaryText: summaryText
        )
    }

    private static func shortStem(_ filename: String) -> String {
        let stem = URL(fileURLWithPath: filename).deletingPathExtension().lastPathComponent
        if let range = stem.range(of: "_DeepPrime", options: .caseInsensitive) {
            return String(stem[..<range.lowerBound])
        }
        return stem
    }

    // MARK: - PhotoKit 严格正序归入 `imports/YYYYMMDD-场次`

    private static func findImportsFolder() -> PHCollectionList? {
        let topLists = PHCollectionList.fetchTopLevelUserCollections(with: nil)
        var importsFolder: PHCollectionList?
        topLists.enumerateObjects { col, _, stop in
            if let list = col as? PHCollectionList, list.localizedTitle == "imports" {
                importsFolder = list
                stop.pointee = true
            }
        }
        return importsFolder
    }

    private static func findImportsAlbum(named albumName: String) -> PHAssetCollection? {
        guard let folder = findImportsFolder() else { return nil }
        let children = PHCollection.fetchCollections(in: folder, options: nil)
        var target: PHAssetCollection?
        children.enumerateObjects { col, _, stop in
            if let alb = col as? PHAssetCollection, col.localizedTitle == albumName {
                target = alb
                stop.pointee = true
            }
        }
        return target
    }

    /// 使用原生 PhotoKit 按严格正序在顶层 `imports` 文件夹中创建/复用相簿并加入本批资产（绝不直接使用 PHFetchResult 默认 Z_PK 顺序）
    private static func placeIntoImportsAlbum(orderedLocalIDs: [String], albumName: String) async throws -> Bool {
        var status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        }
        guard status == .authorized || status == .limited else {
            throw LucidaError("照片已完成顺序导入，但 Lucida 尚未获得 PhotoKit 权限，无法自动归入 imports/\(albumName)。请在「系统设置 → 隐私与安全性 → 照片」允许 Lucida 访问。")
        }

        guard let folder = findImportsFolder() else {
            throw LucidaError("未在苹果「照片」顶层找到 imports 文件夹，已跳过相簿归档。")
        }

        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: orderedLocalIDs, options: nil)
        var fetchedArray: [PHAsset] = []
        fetchedArray.reserveCapacity(fetched.count)
        fetched.enumerateObjects { asset, _, _ in fetchedArray.append(asset) }
        // 关键修复：按 orderedLocalIDs 精确顺序重排，杜绝 PHFetchResult 按 Z_PK 返回导致相簿内乱序
        let orderedAssets = reorderByIdentifier(fetchedArray, orderedIDs: orderedLocalIDs, idOf: \.localIdentifier)
        guard !orderedAssets.isEmpty else { return false }

        let children = PHCollection.fetchCollections(in: folder, options: nil)
        var existingAlbum: PHAssetCollection?
        var existingTitles: [String] = []
        children.enumerateObjects { col, _, _ in
            let title = col.localizedTitle ?? ""
            existingTitles.append(title)
            if let alb = col as? PHAssetCollection, title == albumName {
                existingAlbum = alb
            }
        }

        try await PHPhotoLibrary.shared().performChanges {
            if let existing = existingAlbum {
                PHAssetCollectionChangeRequest(for: existing)?.addAssets(orderedAssets as NSArray)
            } else {
                let insertIdx = chronologicalInsertIndex(for: albumName, existingTitles: existingTitles)
                let createReq = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: albumName)
                createReq.addAssets(orderedAssets as NSArray)
                if let folderReq = PHCollectionListChangeRequest(for: folder) {
                    folderReq.insertChildCollections([createReq.placeholderForCreatedAssetCollection] as NSArray, at: IndexSet(integer: insertIdx))
                }
            }
        }

        // 若是复用已有相簿（例如同场二次补导），检查整本相簿是否存在拍摄时间倒序，如有则按时间正序重排相簿内顺序
        if let existing = existingAlbum {
            let currentFetch = PHAsset.fetchAssets(in: existing, options: nil)
            var allInAlbum: [PHAsset] = []
            allInAlbum.reserveCapacity(currentFetch.count)
            currentFetch.enumerateObjects { asset, _, _ in allInAlbum.append(asset) }

            var rankMap: [String: Int] = [:]
            for (idx, lid) in orderedLocalIDs.enumerated() {
                rankMap[lid] = idx
            }

            let sortedAll = allInAlbum.sorted { a, b in
                let da = a.creationDate?.timeIntervalSince1970 ?? 0
                let db = b.creationDate?.timeIntervalSince1970 ?? 0
                if abs(da - db) > 0.001 { return da < db }
                let ra = rankMap[a.localIdentifier] ?? Int.max
                let rb = rankMap[b.localIdentifier] ?? Int.max
                if ra != rb { return ra < rb }
                return a.localIdentifier < b.localIdentifier
            }

            let needsReorder = zip(allInAlbum, sortedAll).contains { $0.localIdentifier != $1.localIdentifier }
            if needsReorder {
                try await PHPhotoLibrary.shared().performChanges {
                    if let req = PHAssetCollectionChangeRequest(for: existing, assets: currentFetch) {
                        req.removeAssets(allInAlbum as NSArray)
                        req.addAssets(sortedAll as NSArray)
                    }
                }
            }
        }
        return true
    }

    // MARK: - iCloud 上云进度监控

    /// 只读查询 Photos.sqlite 本批资产的 iCloud 上云进度
    public static func queryCloudProgress(uuids: [String]) throws -> (ready: Int, readyBytes: Int64, totalBytes: Int64) {
        guard !uuids.isEmpty else { return (0, 0, 0) }
        let dbURL = try activePhotosDatabase()
        let handle = try openReadOnlySQLite(at: dbURL)
        defer { sqlite3_close(handle) }

        var ready = 0
        var readyBytes: Int64 = 0
        var totalBytes: Int64 = 0

        let chunkSize = 200
        for start in stride(from: 0, to: uuids.count, by: chunkSize) {
            let group = Array(uuids[start..<min(start + chunkSize, uuids.count)])
            let placeholders = Array(repeating: "?", count: group.count).joined(separator: ",")
            let sql = """
            SELECT (a.ZCLOUDLOCALSTATE = 1 AND m.ZCLOUDLOCALSTATE = 3 AND a.ZCLOUDASSETGUID IS NOT NULL),
                   COALESCE(b.ZORIGINALFILESIZE, 0)
            FROM ZASSET a
            LEFT JOIN ZCLOUDMASTER m ON a.ZMASTER = m.Z_PK
            LEFT JOIN ZADDITIONALASSETATTRIBUTES b ON a.ZADDITIONALATTRIBUTES = b.Z_PK
            WHERE a.ZTRASHEDSTATE = 0 AND a.ZUUID IN (\(placeholders))
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let s = stmt else { continue }
            defer { sqlite3_finalize(s) }
            for (idx, u) in group.enumerated() {
                sqlite3_bind_text(s, Int32(idx + 1), (u as NSString).utf8String, -1, nil)
            }
            while sqlite3_step(s) == SQLITE_ROW {
                let confirmed = sqlite3_column_int(s, 0) != 0
                let size = sqlite3_column_int64(s, 1)
                totalBytes += size
                if confirmed {
                    ready += 1
                    readyBytes += size
                }
            }
        }
        return (ready, readyBytes, totalBytes)
    }

    /// 采样系统 Photos/cloudphotod 进程实时上行字节数
    public static func samplePhotosNetworkBytesOut() -> [String: Int64] {
        let names = ["cloudphotod", "photolibraryd", "Photos"]
        var args = ["-P", "-n", "-x", "-L", "1", "-J", "bytes_out"]
        for n in names { args += ["-p", n] }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try? p.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(data: outData, encoding: .utf8) ?? ""
        var map: [String: Int64] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: ",")
            if parts.count >= 2, let bytes = Int64(parts[1].trimmingCharacters(in: .whitespaces)) {
                let procKey = String(parts[0])
                if names.contains(where: { procKey.hasPrefix($0 + ".") }) {
                    map[procKey] = bytes
                }
            }
        }
        return map
    }
}
