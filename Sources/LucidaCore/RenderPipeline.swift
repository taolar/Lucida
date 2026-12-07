import Foundation
import Darwin

/// 极速流式导出管线：双 Photoshop 后台动态并发 + Lightroom 4 路参考流 + 40 核 Metal 1:1 Oklab 融合 + 常驻 ExifTool
public enum RenderPipeline {
    public struct PhotoshopLane: Sendable, Equatable, Hashable {
        public let name: String
        public let appPath: String

        public init(name: String, appPath: String) {
            self.name = name
            self.appPath = appPath
        }
    }

    /// 启动前的 Photoshop 通道实时探测结果
    public struct PhotoshopLaneProbe: Sendable, Equatable {
        public let lane: PhotoshopLane
        public let wasRunningBefore: Bool
        /// nil 表示进程已在运行但 AppleEvent 无法查询文档数（如正打开模态对话框/滤镜窗口）
        public let openDocumentCount: Int?

        public init(lane: PhotoshopLane, wasRunningBefore: Bool, openDocumentCount: Int?) {
            self.lane = lane
            self.wasRunningBefore = wasRunningBefore
            self.openDocumentCount = openDocumentCount
        }

        public var isModalBlocked: Bool {
            wasRunningBefore && openDocumentCount == nil
        }

        public var hasUserOpenDocuments: Bool {
            guard wasRunningBefore, let cnt = openDocumentCount else { return false }
            return cnt > 0
        }
    }

    public struct LaneSelectionDecision: Sendable, Equatable {
        public let chosenProbes: [PhotoshopLaneProbe]
        public let sharedWithUserDocuments: Bool

        public init(chosenProbes: [PhotoshopLaneProbe], sharedWithUserDocuments: Bool) {
            self.chosenProbes = chosenProbes
            self.sharedWithUserDocuments = sharedWithUserDocuments
        }
    }

    /// 智能筛选本次导出的 Photoshop 通道：
    /// 1. 排除处于模态对话框阻塞中的已运行 PS；
    /// 2. 只要存在空闲通道（未启动的 PS，或已启动但打开文档数 == 0 的 PS），即完全绕开用户正在修图（openDocumentCount > 0）的 PS；
    /// 3. 仅当所有可用 PS 均打开了用户文档时，才降级进入安全共享模式（不隐藏、不退进程、不禁撤销历史、恢复原活跃文档）。
    public static func selectLanesForJob(_ probes: [PhotoshopLaneProbe]) throws -> LaneSelectionDecision {
        let responsive = probes.filter { !$0.isModalBlocked }
        guard !responsive.isEmpty else {
            throw LucidaError("检测到正在运行的 Photoshop 当前打开了模态对话框，请先关闭对话框后再试。")
        }
        let cleanLanes = responsive.filter { !$0.hasUserOpenDocuments }
        if !cleanLanes.isEmpty {
            return LaneSelectionDecision(chosenProbes: cleanLanes, sharedWithUserDocuments: false)
        }
        return LaneSelectionDecision(chosenProbes: responsive, sharedWithUserDocuments: true)
    }

    /// 判定单个通道在导出结束后是否应当自动退出：
    /// 铁律：仅当「由 Lucida 本次新唤醒」且「实时复查当前打开文档数严格 == 0」时才允许退出。
    public static func shouldAutoQuitLane(launchedByLucida: Bool, currentOpenDocuments: Int?) -> Bool {
        guard launchedByLucida, let docs = currentOpenDocuments else { return false }
        return docs == 0
    }

    private static let preferredPSApps: [(String, String)] = [
        ("PS2026", "/Applications/Adobe Photoshop 2026/Adobe Photoshop 2026.app"),
        ("PS2027", "/Applications/Adobe Photoshop 2027/Adobe Photoshop 2027.app"),
        ("PS2025", "/Applications/Adobe Photoshop 2025/Adobe Photoshop 2025.app"),
    ]

    public static func discoverPhotoshopLanes(maxLanes: Int = 2) -> [PhotoshopLane] {
        let fm = FileManager.default
        var lanes: [PhotoshopLane] = []
        var seen = Set<String>()
        for (name, path) in preferredPSApps {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue, !seen.contains(path) {
                lanes.append(PhotoshopLane(name: name, appPath: path))
                seen.insert(path)
                if lanes.count >= maxLanes { return lanes }
            }
        }
        return lanes
    }

    private static let psBootLock = NSLock()

    /// 查询指定 Photoshop 版本当前存活的主进程 PID 列表（精确匹配主可执行文件，排除 LogTransport2 等子助手）
    public static func runningPhotoshopPIDs(_ lane: PhotoshopLane) -> [Int32] {
        let exeName = URL(fileURLWithPath: lane.appPath).deletingPathExtension().lastPathComponent
        let exactBin = "\(lane.appPath)/Contents/MacOS/\(exeName)"
        let pg = Process()
        pg.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pg.arguments = ["-f", exactBin]
        let out = Pipe()
        pg.standardOutput = out
        pg.standardError = FileHandle.nullDevice
        try? pg.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        pg.waitUntilExit()
        guard pg.terminationStatus == 0 else { return [] }
        let text = String(data: data, encoding: .utf8) ?? ""
        return text
            .split(whereSeparator: \.isNewline)
            .compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// 查询指定运行中 Photoshop 的打开文档数；若超时或模态弹窗阻塞返回 nil
    public static func queryOpenDocumentCount(_ lane: PhotoshopLane, timeoutSeconds: Int = 6) -> Int? {
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = [
            "-e",
            "with timeout of \(timeoutSeconds) seconds\ntell application \"\(lane.appPath)\" to return (count of documents)\nend timeout"
        ]
        let out = Pipe()
        osa.standardOutput = out
        osa.standardError = FileHandle.nullDevice
        do {
            try osa.run()
        } catch {
            return nil
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        osa.waitUntilExit()
        guard osa.terminationStatus == 0 else { return nil }
        let trimmed = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(trimmed)
    }

    /// 隐藏由 Lucida 新唤醒的 Photoshop 空壳主窗口（按精确 PID 隐藏，绝不触碰用户正在使用的其他 PS）
    private static func hidePhotoshopProcess(pids: [Int32]) {
        guard !pids.isEmpty else { return }
        for pid in pids {
            let osa = Process()
            osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            osa.arguments = [
                "-e",
                "with timeout of 3 seconds\ntell application \"System Events\" to set visible of (every process whose unix id is \(pid)) to false\nend timeout"
            ]
            osa.standardOutput = FileHandle.nullDevice
            osa.standardError = FileHandle.nullDevice
            try? osa.run()
            osa.waitUntilExit()
        }
    }

    /// 安全无痕退出由 Lucida 唤醒且当前确认无打开文档的空闲 Photoshop
    public static func quitIdlePhotoshop(_ lane: PhotoshopLane) {
        guard !runningPhotoshopPIDs(lane).isEmpty else { return }
        let liveDocs = queryOpenDocumentCount(lane, timeoutSeconds: 6)
        guard shouldAutoQuitLane(launchedByLucida: true, currentOpenDocuments: liveDocs) else {
            return
        }

        // 通过 Photoshop 原生 ActionDescriptor 静默退出（带原子 app.documents.length == 0 二次保护，绕开 macOS AppleEvent quit 失效问题）
        let osa = Process()
        osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        osa.arguments = [
            "-e",
            "with timeout of 8 seconds\ntell application \"\(lane.appPath)\" to do javascript \"if (app.documents.length == 0) { executeAction(charIDToTypeID('quit'), undefined, DialogModes.NO); }\"\nend timeout"
        ]
        osa.standardOutput = FileHandle.nullDevice
        osa.standardError = FileHandle.nullDevice
        try? osa.run()
        osa.waitUntilExit()

        let graceDeadline = Date().addingTimeInterval(5.0)
        while Date() < graceDeadline {
            if runningPhotoshopPIDs(lane).isEmpty { return }
            Thread.sleep(forTimeInterval: 0.15)
        }

        // 若因 UXP 主页驻留超 5s 仍未退出，二次确认无用户文档后发送 SIGTERM 兜底回收
        let remaining = runningPhotoshopPIDs(lane)
        guard !remaining.isEmpty else { return }
        if let recheck = queryOpenDocumentCount(lane, timeoutSeconds: 2), recheck > 0 {
            return
        }
        for pid in remaining {
            Darwin.kill(pid, SIGTERM)
        }
        let termDeadline = Date().addingTimeInterval(2.0)
        while Date() < termDeadline {
            if runningPhotoshopPIDs(lane).isEmpty { return }
            Thread.sleep(forTimeInterval: 0.15)
        }
    }

    /// 单次导出任务的 Photoshop 生命周期租约（负责按需避让用户工作区与结束后自动回收新唤醒实例）
    public final class PhotoshopLease: @unchecked Sendable {
        public let lanes: [PhotoshopLane]
        public let sharedWithUserDocuments: Bool
        private let preExistingPaths: Set<String>
        private let lock = NSLock()
        private var launchedByLucida: [String: PhotoshopLane] = [:]
        private var released = false

        init(lanes: [PhotoshopLane], preExistingPaths: Set<String>, launchedByLucida: [PhotoshopLane], sharedWithUserDocuments: Bool) {
            self.lanes = lanes
            self.preExistingPaths = preExistingPaths
            self.sharedWithUserDocuments = sharedWithUserDocuments
            for l in launchedByLucida {
                self.launchedByLucida[l.appPath] = l
            }
        }

        public func wasPreExisting(_ lane: PhotoshopLane) -> Bool {
            preExistingPaths.contains(lane.appPath)
        }

        public func markLaunchedByLucida(_ lane: PhotoshopLane) {
            lock.lock()
            launchedByLucida[lane.appPath] = lane
            lock.unlock()
        }

        /// 结束/取消/异常时并行安全回收所有由 Lucida 唤醒且当前无打开文档的 PS 实例
        public func release() {
            lock.lock()
            if released {
                lock.unlock()
                return
            }
            released = true
            let toQuit = Array(launchedByLucida.values)
            lock.unlock()

            guard !toQuit.isEmpty else { return }
            let group = DispatchGroup()
            for lane in toQuit {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    defer { group.leave() }
                    RenderPipeline.quitIdlePhotoshop(lane)
                }
            }
            group.wait()
        }
    }

    /// 探测所有已安装 PS 的实时状态，按用户保护策略筛选并并行唤醒本次所需通道
    public static func acquirePhotoshopLease(
        maxLanes: Int = 2,
        onStatus: ((String) -> Void)? = nil
    ) throws -> PhotoshopLease {
        let candidates = discoverPhotoshopLanes(maxLanes: maxLanes)
        guard !candidates.isEmpty else {
            throw LucidaError("未检测到 Adobe Photoshop，无法渲染降噪 DNG。")
        }

        // 1. 探测每个候选通道是否已在运行及其打开文档数
        let probes: [PhotoshopLaneProbe] = candidates.map { lane in
            let pids = runningPhotoshopPIDs(lane)
            if pids.isEmpty {
                return PhotoshopLaneProbe(lane: lane, wasRunningBefore: false, openDocumentCount: 0)
            }
            let docs = queryOpenDocumentCount(lane, timeoutSeconds: 6)
            return PhotoshopLaneProbe(lane: lane, wasRunningBefore: true, openDocumentCount: docs)
        }

        // 2. 执行智能避让筛选
        let decision = try selectLanesForJob(probes)
        let chosenProbes = decision.chosenProbes
        let chosenLanes = chosenProbes.map(\.lane)
        let preExisting = Set(chosenProbes.filter(\.wasRunningBefore).map(\.lane.appPath))

        let laneNames = chosenLanes.map(\.name).joined(separator: " + ")
        if decision.sharedWithUserDocuments {
            onStatus?("检测到 Photoshop 正在修图，将以无损共享模式使用 \(laneNames)…")
        } else if chosenProbes.count < candidates.count {
            onStatus?("已自动避开您正在使用的 Photoshop，后台唤醒 \(laneNames)…")
        } else {
            onStatus?("正在并行唤醒 \(laneNames)…")
        }

        // 3. 并行唤醒选中的通道（仅隐藏 Lucida 新唤醒的实例）
        let bootGroup = DispatchGroup()
        let bootLock = NSLock()
        var bootErr: Error?
        var launched: [PhotoshopLane] = []

        for probe in chosenProbes {
            bootGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { bootGroup.leave() }
                do {
                    let didLaunch = try ensurePhotoshopRunning(probe.lane, hideIfLaunched: !probe.wasRunningBefore)
                    if didLaunch {
                        bootLock.lock()
                        launched.append(probe.lane)
                        bootLock.unlock()
                    }
                } catch {
                    bootLock.lock()
                    if bootErr == nil { bootErr = error }
                    bootLock.unlock()
                }
            }
        }
        bootGroup.wait()

        let lease = PhotoshopLease(
            lanes: chosenLanes,
            preExistingPaths: preExisting,
            launchedByLucida: launched,
            sharedWithUserDocuments: decision.sharedWithUserDocuments
        )
        if let err = bootErr {
            lease.release()
            throw err
        }
        return lease
    }

    @discardableResult
    public static func ensurePhotoshopRunning(_ lane: PhotoshopLane, hideIfLaunched: Bool = true) throws -> Bool {
        psBootLock.lock()
        let alreadyRunning = !runningPhotoshopPIDs(lane).isEmpty
        if !alreadyRunning {
            let op = Process()
            op.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            op.arguments = ["-g", "-j", "-a", lane.appPath]
            try? op.run()
            op.waitUntilExit()
        }
        psBootLock.unlock()

        for _ in 0..<40 {
            let osa = Process()
            osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            osa.arguments = ["-e", "with timeout of 10 seconds\ntell application \"\(lane.appPath)\" to get version\nend timeout"]
            let out = Pipe()
            osa.standardOutput = out
            osa.standardError = FileHandle.nullDevice
            try? osa.run()
            let outData = out.fileHandleForReading.readDataToEndOfFile()
            osa.waitUntilExit()
            if osa.terminationStatus == 0 {
                let s = String(data: outData, encoding: .utf8) ?? ""
                if !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !alreadyRunning && hideIfLaunched {
                        hidePhotoshopProcess(pids: runningPhotoshopPIDs(lane))
                    }
                    return !alreadyRunning
                }
            }
            Thread.sleep(forTimeInterval: 1.0)
        }
        throw LucidaError("无法连接或启动 \(lane.name)（\(lane.appPath)）")
    }

    public static func renderSingleDngInPS(
        lane: PhotoshopLane,
        dngURL: URL,
        outTiff: URL,
        colorSpace: OutputColorSpace,
        jsxURL: URL,
        purgeCache: Bool,
        maxEdge: Int? = nil,
        wasPreExistingUserPS: Bool = false,
        lease: PhotoshopLease? = nil
    ) throws {
        func jsEscape(_ s: String) -> String {
            let data = try! JSONSerialization.data(withJSONObject: [s])
            let str = String(data: data, encoding: .utf8)!
            return String(str.dropFirst().dropLast())
        }
        // 绝不对用户原本已开启的 PS 或存在任何已打开文档的 PS 执行 ALLCACHES（保护用户撤销历史与剪贴板）
        let purgeStmt = (purgeCache && !wasPreExistingUserPS)
            ? "if (app.documents.length == 0) { try { app.purge(PurgeTarget.ALLCACHES); } catch (ep) {} }"
            : ""
        let resizeStmt: String
        if let edge = maxEdge {
            resizeStmt = """
            var wPx = doc.width.as("px");
            var hPx = doc.height.as("px");
            var maxDim = Math.max(wPx, hPx);
            if (maxDim > \(edge)) {
                var scale = \(edge) / maxDim;
                doc.resizeImage(UnitValue(Math.round(wPx * scale), "px"), UnitValue(Math.round(hPx * scale), "px"), null, ResampleMethod.BICUBIC);
            }
            """
        } else {
            resizeStmt = ""
        }
        let jsx = """
        #target photoshop
        var prevDialogs = app.displayDialogs;
        var prevActive = null;
        try { if (app.documents.length > 0) prevActive = app.activeDocument; } catch (ePrev) {}
        app.displayDialogs = DialogModes.NO;
        var srcFile = new File(\(jsEscape(dngURL.path)));
        var outFile = new File(\(jsEscape(outTiff.path)));
        var opts = new TiffSaveOptions();
        opts.imageCompression = TIFFEncoding.NONE;
        opts.byteOrder = ByteOrder.IBM;
        opts.embedColorProfile = true;
        opts.layers = false;
        var result = "OK";
        var doc = null;
        try {
            try {
                var crOpts = new CameraRawOpenOptions();
                crOpts.bitsPerChannel = BitsPerChannelType.SIXTEEN;
                crOpts.space = \(colorSpace == .sRGB ? "ColorSpaceType.SRGB" : "ColorSpaceType.PROPHOTORGB");
                doc = app.open(srcFile, crOpts);
            } catch (eCr) {
                doc = app.open(srcFile);
            }
            if (doc.bitsPerChannel != BitsPerChannelType.SIXTEEN) {
                doc.bitsPerChannel = BitsPerChannelType.SIXTEEN;
            }
            if (doc.colorProfileName != \(jsEscape(colorSpace.psProfileName))) {
                doc.convertProfile(\(jsEscape(colorSpace.psProfileName)), Intent.RELATIVECOLORIMETRIC, true, false);
            }
            \(resizeStmt)
            doc.saveAs(outFile, opts, true, Extension.LOWERCASE);
            doc.close(SaveOptions.DONOTSAVECHANGES);
            doc = null;
        } catch (e) {
            result = "ERR:" + e.toString();
            try { if (doc != null) doc.close(SaveOptions.DONOTSAVECHANGES); } catch (e2) {}
        } finally {
            try { if (prevActive != null) app.activeDocument = prevActive; } catch (eAct) {}
            try { app.displayDialogs = prevDialogs; } catch (eDlg) {}
        }
        \(purgeStmt)
        result;
        """
        try jsx.write(to: jsxURL, atomically: true, encoding: .utf8)

        for attempt in 0..<2 {
            let osa = Process()
            osa.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            osa.arguments = ["-e", "with timeout of 120 seconds\ntell application \"\(lane.appPath)\" to do javascript file \"\(jsxURL.path)\"\nend timeout"]
            let outP = Pipe(), errP = Pipe()
            osa.standardOutput = outP
            osa.standardError = errP
            try osa.run()
            var outData = Data(), errData = Data()
            let ioGroup = DispatchGroup()
            ioGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async { outData = outP.fileHandleForReading.readDataToEndOfFile(); ioGroup.leave() }
            ioGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async { errData = errP.fileHandleForReading.readDataToEndOfFile(); ioGroup.leave() }
            ioGroup.wait()
            osa.waitUntilExit()
            let outStr = (String(data: outData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if osa.terminationStatus == 0 && outStr == "OK",
               let attrs = try? FileManager.default.attributesOfItem(atPath: outTiff.path),
               let sz = attrs[.size] as? NSNumber, sz.int64Value > 65536 {
                return
            }
            if attempt == 0 {
                let didLaunch = try ensurePhotoshopRunning(lane, hideIfLaunched: !wasPreExistingUserPS)
                if didLaunch {
                    lease?.markLaunchedByLucida(lane)
                }
                Thread.sleep(forTimeInterval: 0.5)
                continue
            }
            let errStr = (String(data: errData, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            throw LucidaError("\(lane.name) 显影 \(dngURL.lastPathComponent) 失败：\(outStr.isEmpty ? errStr : outStr)")
        }
    }

    public struct ExportItem {
        public let index: Int
        public let sourceRaw: URL
        public let dngURL: URL?
        public let outputHeic: URL

        public init(index: Int, sourceRaw: URL, dngURL: URL?, outputHeic: URL) {
            self.index = index
            self.sourceRaw = sourceRaw
            self.dngURL = dngURL
            self.outputHeic = outputHeic
        }
    }

    /// 运行完整极速导出管线（自动按是否存在降噪 DNG 切换 1:1 零畸变 Oklab 融合或原片直出）
    public static func runExport(
        items: [ExportItem],
        useDenoised: Bool,
        colorSpace: OutputColorSpace,
        heicQuality: Int,
        updatedGPSSources: Set<String>,
        ipc: LightroomIPC,
        exifPool: ExifToolPool,
        isCancelled: @escaping () -> Bool,
        progress: @escaping (Int, Int, String) -> Void
    ) throws -> [URL] {
        guard !items.isEmpty else { return [] }
        let fm = FileManager.default
        let finalDir = items[0].outputHeic.deletingLastPathComponent()
        try fm.createDirectory(at: finalDir, withIntermediateDirectories: true)

        let scratchBase: URL = {
            if useDenoised, let dngParent = items[0].dngURL?.deletingLastPathComponent(),
               fm.isWritableFile(atPath: dngParent.path) {
                return dngParent
            }
            return finalDir
        }()
        let scratch = scratchBase.appendingPathComponent(".lucida-work-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let natReadyDir = scratch.appendingPathComponent("nat-ready", isDirectory: true)
        let carriersPath = scratch.appendingPathComponent("carriers.json")
        try fm.createDirectory(at: natReadyDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }

        // 降噪成片仅需 Lightroom 瞬间收集未落盘 XMP/ACR 载体（carriersOnly=true），无需导出 4096px 带噪原片 TIFF；
        // 原片直出则由 Lightroom 4 路全分辨率并发导出。
        let lrRespURL = try ipc.requestStartRender(
            photoPaths: items.map(\.sourceRaw.path),
            fromDng: useDenoised,
            colorSpace: colorSpace,
            maxEdge: nil,
            natReadyDir: natReadyDir,
            carriersOutPath: carriersPath,
            carriersOnly: useDenoised
        )

        if !useDenoised {
            return try runDirectStream(
                items: items, natReadyDir: natReadyDir, lrRespURL: lrRespURL,
                scratch: scratch, colorSpace: colorSpace, heicQuality: heicQuality,
                updatedGPSSources: updatedGPSSources, ipc: ipc, exifPool: exifPool,
                isCancelled: isCancelled, progress: progress
            )
        } else {
            return try runDenoisedDirectStream(
                items: items, natReadyDir: natReadyDir, carriersPath: carriersPath, lrRespURL: lrRespURL,
                scratch: scratch, colorSpace: colorSpace, heicQuality: heicQuality,
                updatedGPSSources: updatedGPSSources, ipc: ipc, exifPool: exifPool,
                isCancelled: isCancelled, progress: progress
            )
        }
    }

    private static func runDirectStream(
        items: [ExportItem],
        natReadyDir: URL,
        lrRespURL: URL,
        scratch: URL,
        colorSpace: OutputColorSpace,
        heicQuality: Int,
        updatedGPSSources: Set<String>,
        ipc: LightroomIPC,
        exifPool: ExifToolPool,
        isCancelled: @escaping () -> Bool,
        progress: @escaping (Int, Int, String) -> Void
    ) throws -> [URL] {
        let total = items.count
        let lock = NSLock()
        var done = 0
        var firstError: Error?
        let group = DispatchGroup()
        let encQueue = DispatchQueue(label: "io.github.taolar.Lucida.directEncode", attributes: .concurrent)
        let sem = DispatchSemaphore(value: min(8, max(2, total)))
        var seen = Set<Int>()

        while seen.count < total {
            if isCancelled() {
                ipc.sendCancel()
                throw LucidaError("已停止导出。")
            }
            lock.lock(); let err = firstError; lock.unlock()
            if let err { throw err }

            var foundAny = false
            for item in items where !seen.contains(item.index) {
                let marker = natReadyDir.appendingPathComponent("\(item.index).json")
                if FileManager.default.fileExists(atPath: marker.path),
                   let data = try? Data(contentsOf: marker),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let tiffPath = obj["tiff"] as? String,
                   FileManager.default.fileExists(atPath: tiffPath) {
                    seen.insert(item.index)
                    foundAny = true
                    let srcTiff = URL(fileURLWithPath: tiffPath)
                    sem.wait()
                    group.enter()
                    encQueue.async {
                        defer {
                            try? FileManager.default.removeItem(at: srcTiff)
                            try? FileManager.default.removeItem(at: marker)
                            sem.signal()
                            group.leave()
                        }
                        do {
                            let tmpHeic = scratch.appendingPathComponent(String(format: "%04d_%@", item.index, item.outputHeic.lastPathComponent))
                            _ = try MetalFusionEngine.shared.encodeDirect(
                                sourceTiff: srcTiff, outputHeic: tmpHeic,
                                quality: heicQuality, colorSpace: colorSpace
                            )
                            _ = try exifPool.copyMetadataAndMintInstanceID(
                                toHeic: tmpHeic, sourceRaw: item.sourceRaw,
                                xmpCarrier: nil, fromDng: false, srcTiff: srcTiff,
                                updatedGPS: updatedGPSSources.contains(item.sourceRaw.path)
                            )
                            if FileManager.default.fileExists(atPath: item.outputHeic.path) {
                                try FileManager.default.removeItem(at: item.outputHeic)
                            }
                            try FileManager.default.moveItem(at: tmpHeic, to: item.outputHeic)
                            lock.lock()
                            done += 1
                            let d = done
                            lock.unlock()
                            progress(d, total, "原片直出 · 已完成 \(d)/\(total) 张")
                        } catch {
                            lock.lock(); if firstError == nil { firstError = error }; lock.unlock()
                        }
                    }
                }
            }
            if !foundAny {
                if FileManager.default.fileExists(atPath: natReadyDir.appendingPathComponent("_abort.json").path) {
                    break
                }
                Thread.sleep(forTimeInterval: 0.06)
            }
        }
        group.wait()
        try ipc.waitForResponse(lrRespURL, timeout: 60)
        if let err = firstError { throw err }
        return items.map(\.outputHeic)
    }

    /// 联机降噪原生直出：双路 Photoshop Camera Raw 全尺寸显影 + 并发 10-bit 硬件 HEIC 编码（彻底零双图融合伪影）
    private static func runDenoisedDirectStream(
        items: [ExportItem],
        natReadyDir: URL,
        carriersPath: URL,
        lrRespURL: URL,
        scratch: URL,
        colorSpace: OutputColorSpace,
        heicQuality: Int,
        updatedGPSSources: Set<String>,
        ipc: LightroomIPC,
        exifPool: ExifToolPool,
        isCancelled: @escaping () -> Bool,
        progress: @escaping (Int, Int, String) -> Void
    ) throws -> [URL] {
        let total = items.count
        let psLease = try acquirePhotoshopLease(maxLanes: 2) { status in
            progress(0, total, status)
        }
        defer { psLease.release() }
        let lanes = psLease.lanes

        // 等待 Lightroom 写入 carriers.json（若全部侧车已落盘则瞬间就绪）
        let carrierDeadline = Date().addingTimeInterval(600)
        while !FileManager.default.fileExists(atPath: carriersPath.path) && Date() < carrierDeadline {
            if isCancelled() { ipc.sendCancel(); throw LucidaError("已停止导出。") }
            if FileManager.default.fileExists(atPath: natReadyDir.appendingPathComponent("_abort.json").path) { break }
            Thread.sleep(forTimeInterval: 0.08)
        }
        var carriers: [Int: URL] = [:]
        if let data = try? Data(contentsOf: carriersPath),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            for (k, v) in raw {
                if let i = Int(k) { carriers[i] = URL(fileURLWithPath: v) }
            }
        }

        let stateLock = NSLock()
        var doneCount = 0
        var psDoneCount = 0
        var firstError: Error?

        let encGroup = DispatchGroup()
        let encQueue = DispatchQueue(label: "io.github.taolar.Lucida.directHeic", attributes: .concurrent)
        let encSem = DispatchSemaphore(value: min(8, max(2, total)))

        let queueLock = NSLock()
        var pendingIndices = items.map(\.index)
        let psGroup = DispatchGroup()

        for lane in lanes {
            psGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { psGroup.leave() }
                let jsxURL = scratch.appendingPathComponent("render_\(lane.name).jsx")
                var rendered = 0
                while true {
                    if isCancelled() { return }
                    stateLock.lock(); let hasErr = firstError != nil; stateLock.unlock()
                    if hasErr { return }

                    queueLock.lock()
                    if pendingIndices.isEmpty { queueLock.unlock(); return }
                    let idx = pendingIndices.removeFirst()
                    queueLock.unlock()

                    let item = items[idx - 1]
                    guard let dng = item.dngURL else { continue }
                    let dxoTiff = scratch.appendingPathComponent(String(format: "%04d_dxo.tif", idx))
                    do {
                        let (staged, _) = try DngAdapter.stageTempDng(
                            dngURL: dng, sourceRaw: item.sourceRaw,
                            xmpCarrier: carriers[idx], scratchDir: scratch, index: idx
                        )
                        defer {
                            try? FileManager.default.removeItem(at: staged)
                            try? FileManager.default.removeItem(at: staged.deletingPathExtension().appendingPathExtension("acr"))
                        }
                        rendered += 1
                        try renderSingleDngInPS(
                            lane: lane, dngURL: staged, outTiff: dxoTiff,
                            colorSpace: colorSpace, jsxURL: jsxURL,
                            purgeCache: (rendered % 12 == 0),
                            wasPreExistingUserPS: psLease.wasPreExisting(lane),
                            lease: psLease
                        )
                        stateLock.lock()
                        psDoneCount += 1
                        let d0 = doneCount, pd0 = psDoneCount
                        stateLock.unlock()
                        progress(d0, total, "Camera Raw 原生显影 + 10-bit 直出 · 已成片 \(d0)/\(total) 张（显影 \(pd0)）")

                        // 异步并发硬件 HEIC 编码 + EXIF/GPS/InstanceID 回填
                        encSem.wait()
                        encGroup.enter()
                        encQueue.async {
                            defer {
                                try? FileManager.default.removeItem(at: dxoTiff)
                                encSem.signal()
                                encGroup.leave()
                            }
                            do {
                                if isCancelled() { return }
                                let tmpHeic = scratch.appendingPathComponent(String(format: "%04d_%@", idx, item.outputHeic.lastPathComponent))
                                _ = try MetalFusionEngine.shared.encodeDirect(
                                    sourceTiff: dxoTiff, outputHeic: tmpHeic,
                                    quality: heicQuality, colorSpace: colorSpace
                                )
                                _ = try exifPool.copyMetadataAndMintInstanceID(
                                    toHeic: tmpHeic, sourceRaw: item.sourceRaw,
                                    xmpCarrier: carriers[idx], fromDng: true, srcTiff: nil,
                                    updatedGPS: updatedGPSSources.contains(item.sourceRaw.path)
                                )
                                if FileManager.default.fileExists(atPath: item.outputHeic.path) {
                                    try FileManager.default.removeItem(at: item.outputHeic)
                                }
                                try FileManager.default.moveItem(at: tmpHeic, to: item.outputHeic)
                                stateLock.lock()
                                doneCount += 1
                                let d = doneCount, pd = psDoneCount
                                stateLock.unlock()
                                progress(d, total, "Camera Raw 原生显影 + 10-bit 直出 · 已成片 \(d)/\(total) 张（显影 \(pd)）")
                            } catch {
                                stateLock.lock(); if firstError == nil { firstError = error }; stateLock.unlock()
                            }
                        }
                    } catch {
                        stateLock.lock(); if firstError == nil { firstError = error }; stateLock.unlock()
                        return
                    }
                }
            }
        }

        psGroup.wait()
        encGroup.wait()
        if !isCancelled() {
            try ipc.waitForResponse(lrRespURL, timeout: 60)
        }
        if isCancelled() { throw LucidaError("已停止后续处理。") }
        if let err = firstError { throw err }
        return items.map(\.outputHeic)
    }

    /// 独立模式极速导出管线（无需 Lightroom 连接：双路 Photoshop Camera Raw 自动读取 .xmp/.acr + 40 核 Metal 1:1 融合/直出）
    public static func runStandaloneExport(
        items: [ExportItem],
        useDenoised: Bool,
        colorSpace: OutputColorSpace,
        heicQuality: Int,
        updatedGPSSources: Set<String>,
        exifPool: ExifToolPool,
        isCancelled: @escaping () -> Bool,
        progress: @escaping (Int, Int, String) -> Void
    ) throws -> [URL] {
        guard !items.isEmpty else { return [] }

        let fm = FileManager.default
        let finalDir = items[0].outputHeic.deletingLastPathComponent()
        try fm.createDirectory(at: finalDir, withIntermediateDirectories: true)
        let scratch = finalDir.appendingPathComponent(".lucida-standalone-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: scratch) }

        let total = items.count
        let psLease = try acquirePhotoshopLease(maxLanes: 2) { status in
            progress(0, total, "独立模式 · \(status)")
        }
        defer { psLease.release() }
        let lanes = psLease.lanes

        let stateLock = NSLock()
        var pending = items
        var doneCount = 0
        var firstError: Error?

        let workGroup = DispatchGroup()
        for lane in lanes {
            workGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { workGroup.leave() }
                let jsxURL = scratch.appendingPathComponent("standalone_\(lane.name).jsx")
                var rendered = 0
                while true {
                    if isCancelled() { return }
                    stateLock.lock()
                    let hasErr = firstError != nil
                    if hasErr || pending.isEmpty {
                        stateLock.unlock()
                        return
                    }
                    let item = pending.removeFirst()
                    stateLock.unlock()

                    do {
                        let tmpHeic = scratch.appendingPathComponent(String(format: "%04d_%@", item.index, item.outputHeic.lastPathComponent))
                        if useDenoised, let dng = item.dngURL {
                            let dxoTiff = scratch.appendingPathComponent(String(format: "%04d_dxo.tif", item.index))
                            let (staged, _) = try DngAdapter.stageTempDng(
                                dngURL: dng, sourceRaw: item.sourceRaw,
                                xmpCarrier: item.sourceRaw, scratchDir: scratch, index: item.index
                            )
                            defer {
                                try? FileManager.default.removeItem(at: dxoTiff)
                                try? FileManager.default.removeItem(at: staged)
                                try? FileManager.default.removeItem(at: staged.deletingPathExtension().appendingPathExtension("acr"))
                            }
                            rendered += 1
                            try renderSingleDngInPS(
                                lane: lane, dngURL: staged, outTiff: dxoTiff,
                                colorSpace: colorSpace, jsxURL: jsxURL,
                                purgeCache: (rendered % 12 == 0), maxEdge: nil,
                                wasPreExistingUserPS: psLease.wasPreExisting(lane),
                                lease: psLease
                            )
                            _ = try MetalFusionEngine.shared.encodeDirect(
                                sourceTiff: dxoTiff, outputHeic: tmpHeic,
                                quality: heicQuality, colorSpace: colorSpace
                            )
                            _ = try exifPool.copyMetadataAndMintInstanceID(
                                toHeic: tmpHeic, sourceRaw: item.sourceRaw,
                                xmpCarrier: item.sourceRaw, fromDng: true, srcTiff: nil,
                                updatedGPS: updatedGPSSources.contains(item.sourceRaw.path)
                            )
                        } else {
                            let fullTiff = scratch.appendingPathComponent(String(format: "%04d_full.tif", item.index))
                            defer { try? FileManager.default.removeItem(at: fullTiff) }
                            rendered += 1
                            try renderSingleDngInPS(
                                lane: lane, dngURL: item.sourceRaw, outTiff: fullTiff,
                                colorSpace: colorSpace, jsxURL: jsxURL,
                                purgeCache: (rendered % 10 == 0), maxEdge: nil,
                                wasPreExistingUserPS: psLease.wasPreExisting(lane),
                                lease: psLease
                            )
                            _ = try MetalFusionEngine.shared.encodeDirect(
                                sourceTiff: fullTiff, outputHeic: tmpHeic,
                                quality: heicQuality, colorSpace: colorSpace
                            )
                            _ = try exifPool.copyMetadataAndMintInstanceID(
                                toHeic: tmpHeic, sourceRaw: item.sourceRaw,
                                xmpCarrier: item.sourceRaw, fromDng: false, srcTiff: fullTiff,
                                updatedGPS: updatedGPSSources.contains(item.sourceRaw.path)
                            )
                        }

                        if fm.fileExists(atPath: item.outputHeic.path) {
                            try fm.removeItem(at: item.outputHeic)
                        }
                        try fm.moveItem(at: tmpHeic, to: item.outputHeic)
                        stateLock.lock()
                        doneCount += 1
                        let d = doneCount
                        stateLock.unlock()
                        let modeStr = useDenoised ? "独立 Camera Raw 原生直出" : "独立原片直出"
                        progress(d, total, "\(modeStr) · 已成片 \(d)/\(total) 张")
                    } catch {
                        stateLock.lock(); if firstError == nil { firstError = error }; stateLock.unlock()
                        return
                    }
                }
            }
        }
        workGroup.wait()
        if isCancelled() { throw LucidaError("已停止后续处理。") }
        if let err = firstError { throw err }
        return items.map(\.outputHeic)
    }
}
