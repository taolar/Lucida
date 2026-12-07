import Foundation
import SwiftUI
import AppKit
import LucidaCore

@MainActor
final class AppViewModel: ObservableObject {
    @Published var config: LucidaConfig = LucidaConfig.load()
    @Published var sessionInfo: LightroomSessionInfo?
    @Published var project: ProjectContext?
    @Published var gpsPrecheck: GPSPrecheckSummary = GPSPrecheckSummary()

    // 当前场次可直接查看与编辑的 5 个表单路径（不持久化跨场次污染）
    @Published var projectDirectory: String = ""
    @Published var gpxPath: String = ""
    @Published var denoisedDirectory: String = ""
    @Published var finalDirectory: String = ""
    @Published var customInstanceIDFolder: String = ""

    @Published var showSelectionSheet: Bool = false
    @Published var isRunning: Bool = false
    @Published var isFinished: Bool = false
    @Published var runSucceeded: Bool = false
    @Published var statusHeadline: String = "准备处理"
    @Published var errorMessage: String?
    @Published var stages: [StageProgress] = []
    @Published var elapsedSeconds: Int = 0

    private var ipc: LightroomIPC?
    private var powerAssertion = PowerAssertion()
    private let cancelToken = CancelToken()
    private var timerTask: Task<Void, Never>?
    private var runTask: Task<Void, Never>?
    private var watcherTask: Task<Void, Never>?
    private var lastObservedSessionId: String = ""

    var isLightroomConnected: Bool { sessionInfo != nil && ipc != nil }
    var selectedCount: Int { sessionInfo?.selectedPhotos.count ?? 0 }

    /// 供「确认选片」弹窗展示的当前待处理原片列表
    var previewPhotoPaths: [String] {
        if let sel = sessionInfo?.selectedPhotos, !sel.isEmpty {
            return sel.map(\.path)
        }
        if let proj = project {
            return ProjectResolver.scanProjectRawPhotos(in: proj.cameraDir).map(\.path)
        }
        return []
    }

    var windowTitle: String {
        (isRunning || isFinished) ? "Lucida · 处理进度" : "Lucida · 明室"
    }

    func startActiveSessionWatcher() {
        watcherTask?.cancel()
        watcherTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard let self, !self.isRunning else { continue }
                let ptrURL = LightroomIPC.activeSessionPointerURL
                if FileManager.default.fileExists(atPath: ptrURL.path),
                   let data = try? Data(contentsOf: ptrURL),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let sid = obj["sessionId"] as? String,
                   let sdir = obj["sessionDir"] as? String,
                   sid != self.lastObservedSessionId,
                   FileManager.default.fileExists(atPath: URL(fileURLWithPath: sdir).appendingPathComponent("session.json").path) {
                    self.attachLightroomSession(dir: URL(fileURLWithPath: sdir))
                    NSApp.activate(ignoringOtherApps: true)
                    NSApp.windows.first?.makeKeyAndOrderFront(nil)
                }
            }
        }
    }

    func tryAutoConnectLightroomDaemon() {
        Task.detached(priority: .userInitiated) {
            guard let dir = LightroomIPC.requestDaemonSession(timeout: 1.5) else { return }
            await MainActor.run {
                if !self.isLightroomConnected {
                    self.attachLightroomSession(dir: dir)
                }
            }
        }
    }

    func attachLightroomSession(dir: URL) {
        if let current = ipc, current.sessionDir.standardizedFileURL == dir.standardizedFileURL {
            return
        }
        ipc?.sendClose()
        do {
            let info = try LightroomIPC.loadSession(from: dir)
            self.sessionInfo = info
            self.lastObservedSessionId = info.sessionId
            let bridge = LightroomIPC(sessionDir: dir)
            bridge.startHeartbeat()
            self.ipc = bridge
            if let first = info.selectedPhotos.first {
                applyProjectContext(ProjectResolver.resolve(from: first.url))
            } else if let activeFolder = info.activeFolderPath, !activeFolder.isEmpty {
                applyProjectContext(ProjectResolver.resolve(from: URL(fileURLWithPath: activeFolder)))
            }
            self.isFinished = false
            self.errorMessage = nil
        } catch {
            self.errorMessage = "读取 Lightroom 会话失败：\(error.localizedDescription)"
        }
    }

    func refreshFromLightroom() {
        guard !isRunning else { return }
        if let bridge = ipc {
            Task.detached(priority: .userInitiated) {
                do {
                    let info = try bridge.requestRefreshSelection(timeout: 10)
                    await MainActor.run {
                        self.sessionInfo = info
                        if let first = info.selectedPhotos.first {
                            self.applyProjectContext(ProjectResolver.resolve(from: first.url))
                        } else if let folder = info.activeFolderPath, !folder.isEmpty {
                            self.applyProjectContext(ProjectResolver.resolve(from: URL(fileURLWithPath: folder)))
                        }
                        self.errorMessage = nil
                    }
                } catch {
                    await MainActor.run {
                        self.errorMessage = "同步 Lightroom 选片失败：\(error.localizedDescription)"
                    }
                }
            }
        } else {
            tryAutoConnectLightroomDaemon()
        }
    }

    func selectStandaloneFolder(_ url: URL) {
        self.sessionInfo = nil
        self.ipc?.sendClose()
        self.ipc = nil
        self.isFinished = false
        self.errorMessage = nil
        applyProjectContext(ProjectResolver.resolve(from: url))
    }

    func updateProjectDirectoryFromInput(_ rawPath: String) {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        projectDirectory = trimmed
        guard !trimmed.isEmpty else { return }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir), isDir.boolValue {
            applyProjectContext(ProjectResolver.resolve(from: URL(fileURLWithPath: trimmed)))
        }
    }

    private func applyProjectContext(_ ctx: ProjectContext) {
        self.project = ctx
        self.projectDirectory = ctx.shootRoot.path
        self.gpxPath = ctx.detectedGpx?.path ?? ""
        self.denoisedDirectory = ctx.denoisedDir.path
        self.finalDirectory = ctx.finalDir.path
        runGPSPrecheck()
    }

    func chooseFolderPanel(title: String, initial: URL? = nil, canCreate: Bool = false) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = canCreate
        panel.allowsMultipleSelection = false
        if let initial, FileManager.default.fileExists(atPath: initial.path) {
            panel.directoryURL = initial
        } else if let root = project?.shootRoot, FileManager.default.fileExists(atPath: root.path) {
            panel.directoryURL = root
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    func chooseGpxPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "选择 GPX 轨迹文件"
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.init(filenameExtension: "gpx")!]
        if !gpxPath.isEmpty {
            let parent = URL(fileURLWithPath: gpxPath).deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parent.path) { panel.directoryURL = parent }
        } else if let root = project?.shootRoot {
            panel.directoryURL = root
        }
        return panel.runModal() == .OK ? panel.url : nil
    }

    func runGPSPrecheck() {
        guard let proj = project else {
            gpsPrecheck = GPSPrecheckSummary()
            return
        }
        let targetFiles: [URL]
        if let sel = sessionInfo?.selectedPhotos, !sel.isEmpty {
            targetFiles = sel.map(\.url)
        } else {
            targetFiles = ProjectResolver.scanProjectRawPhotos(in: proj.shootRoot)
        }
        let gpxName = !gpxPath.isEmpty
            ? URL(fileURLWithPath: gpxPath).lastPathComponent
            : proj.detectedGpx?.lastPathComponent

        gpsPrecheck = GPSPrecheckSummary(total: targetFiles.count, tagged: 0, missing: 0, gpxName: gpxName, checking: true)

        Task.detached(priority: .utility) {
            let pool = ExifToolPool(size: 2)
            defer { pool.closeAll() }
            let result = (try? pool.precheckGPS(files: targetFiles)) ?? (0, targetFiles.count)
            await MainActor.run {
                self.gpsPrecheck = GPSPrecheckSummary(
                    total: targetFiles.count,
                    tagged: result.tagged,
                    missing: result.missing,
                    gpxName: gpxName,
                    checking: false
                )
            }
        }
    }

    func canStart() -> (ok: Bool, reason: String?) {
        let enabled = config.enabledStages
        if enabled.isEmpty { return (false, "请至少勾选一个处理步骤。") }
        if config.geotagEnabled {
            let track = gpxPath.trimmingCharacters(in: .whitespacesAndNewlines)
            if track.isEmpty || !FileManager.default.fileExists(atPath: track) {
                return (false, "「定位标签」已勾选，请先指定有效的 .gpx 轨迹文件。")
            }
        }
        if config.refreshInstanceIDEnabled && config.instanceIDScope == .customFolder {
            let custom = customInstanceIDFolder.trimmingCharacters(in: .whitespacesAndNewlines)
            if custom.isEmpty || !FileManager.default.fileExists(atPath: custom) {
                return (false, "「刷新实例 ID」选择了自定义文件夹，请先指定有效目录。")
            }
        }
        let needsProject = config.geotagEnabled || config.denoiseEnabled || config.exportEnabled || config.importPhotosEnabled
            || (config.refreshInstanceIDEnabled && config.instanceIDScope != .customFolder)
        if needsProject && project == nil {
            return (false, "请先选择「项目目录」，或从 Lightroom 菜单唤起 Lucida。")
        }
        return (true, nil)
    }

    private func buildInitialStages(cfg: LucidaConfig, proj: ProjectContext?) -> [StageProgress] {
        let shootDir = projectDirectory.isEmpty ? (proj?.shootRoot.path ?? "") : projectDirectory
        let dngDest = denoisedDirectory.isEmpty ? (proj?.denoisedDir.path ?? "") : denoisedDirectory
        let finalDest = finalDirectory.isEmpty ? (proj?.finalDir.path ?? "") : finalDirectory
        let iidDest: String = {
            switch cfg.instanceIDScope {
            case .customFolder: return customInstanceIDFolder
            default: return finalDest
            }
        }()
        let albumLabel = cfg.autoAddToImportsAlbum && proj != nil
            ? "照片 · imports/\(proj!.shootName)"
            : "照片 · 个人图库"

        var list: [StageProgress] = [
            StageProgress(stage: .geotag, state: cfg.geotagEnabled ? .pending : .skipped, detail: cfg.geotagEnabled ? "等待开始" : "本次关闭", destination: cfg.geotagEnabled ? shootDir : ""),
            StageProgress(stage: .denoise, state: cfg.denoiseEnabled ? .pending : .skipped, detail: cfg.denoiseEnabled ? "等待开始" : "本次关闭", destination: cfg.denoiseEnabled ? dngDest : ""),
            StageProgress(stage: .exportFinal, state: cfg.exportEnabled ? .pending : .skipped, detail: cfg.exportEnabled ? "等待开始" : "本次关闭", destination: cfg.exportEnabled ? finalDest : ""),
            StageProgress(stage: .refreshInstanceID, state: cfg.refreshInstanceIDEnabled ? .pending : .skipped, detail: cfg.refreshInstanceIDEnabled ? "等待开始" : "本次关闭", destination: cfg.refreshInstanceIDEnabled ? iidDest : ""),
            StageProgress(stage: .importPhotos, state: cfg.importPhotosEnabled ? .pending : .skipped, detail: cfg.importPhotosEnabled ? "等待开始" : "本次关闭", destination: cfg.importPhotosEnabled ? albumLabel : ""),
        ]
        if cfg.monitorCloudEnabled {
            list.append(StageProgress(stage: .cloudSync, state: .pending, detail: "等待开始", destination: "iCloud 照片"))
        }
        return list
    }

    func startPipeline() {
        let check = canStart()
        guard check.ok else {
            errorMessage = check.reason
            return
        }
        config.save()
        errorMessage = nil
        cancelToken.reset()
        isRunning = true
        isFinished = false
        runSucceeded = false
        elapsedSeconds = 0
        statusHeadline = "正在准备…"
        stages = buildInitialStages(cfg: config, proj: project)
        powerAssertion.acquire()

        let startTime = Date()
        timerTask?.cancel()
        timerTask = Task {
            while !Task.isCancelled && self.isRunning {
                self.elapsedSeconds = Int(Date().timeIntervalSince(startTime))
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }

        let snapshotCfg = config
        let snapshotProj = project
        let snapshotSession = sessionInfo
        let snapshotIPC = ipc
        let snapGpx = gpxPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapDenoised = denoisedDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapFinal = finalDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let snapCustomIID = customInstanceIDFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = cancelToken

        runTask = Task.detached(priority: .userInitiated) {
            let exifPool = ExifToolPool(size: 6)
            defer { exifPool.closeAll() }
            do {
                try await self.executeAll(
                    cfg: snapshotCfg,
                    proj: snapshotProj,
                    session: snapshotSession,
                    ipc: snapshotIPC,
                    gpxPath: snapGpx,
                    denoisedDirPath: snapDenoised,
                    finalDirPath: snapFinal,
                    customIIDPath: snapCustomIID,
                    cancelToken: token,
                    exifPool: exifPool
                )
                await MainActor.run {
                    self.finishRun(success: true, headline: "处理完成", error: nil)
                }
            } catch {
                let cancelled = token.isCancelled
                await MainActor.run {
                    self.finishRun(
                        success: false,
                        headline: cancelled ? "已停止" : "处理未完成",
                        error: cancelled ? nil : error.localizedDescription
                    )
                }
            }
        }
    }

    func cancelPipeline() {
        cancelToken.cancel()
        ipc?.sendCancel()
        statusHeadline = "正在安全停止当前步骤…"
    }

    func shutdown() {
        cancelToken.cancel()
        watcherTask?.cancel()
        timerTask?.cancel()
        ipc?.sendClose()
        powerAssertion.release()
    }

    /// 仅供 `--snapshot-progress-ui` 渲染核验进度页布局
    func populateDemoProgressForSnapshot() {
        let now = Date()
        isRunning = false
        isFinished = true
        runSucceeded = true
        statusHeadline = "处理完成"
        elapsedSeconds = 48
        let sampleRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/SampleShoots/20261129-SampleShoot/camera").path
        let base = finalDirectory.isEmpty ? "\(sampleRoot)/final" : finalDirectory
        let dngBase = denoisedDirectory.isEmpty ? "\(sampleRoot)/denoised" : denoisedDirectory
        let shootName = project?.shootName ?? "20261129-SampleShoot"
        stages = [
            StageProgress(stage: .geotag, state: .skipped, detail: "本次关闭", destination: ""),
            StageProgress(stage: .denoise, state: .done, done: 12, total: 12, detail: "DeepPRIME XD3 · 光学矫正关闭 + DCP 已嵌入", throughput: "2.1 秒/张", destination: dngBase, startedAt: now.addingTimeInterval(-48), endedAt: now.addingTimeInterval(-23)),
            StageProgress(stage: .exportFinal, state: .done, done: 12, total: 12, detail: "1:1 零畸变降噪成片 · Display P3 · 质量 85%", throughput: "1.6 秒/张", destination: base, startedAt: now.addingTimeInterval(-23), endedAt: now.addingTimeInterval(-4)),
            StageProgress(stage: .refreshInstanceID, state: .done, done: 12, total: 12, detail: "全部 12 项已铸造唯一实例 ID（保纳秒时间）", throughput: "18.5 项/秒", destination: base, startedAt: now.addingTimeInterval(-4), endedAt: now.addingTimeInterval(-3)),
            StageProgress(stage: .importPhotos, state: .done, done: 12, total: 12, detail: "独立批次入库 12 项 · 已正序归入相簿", throughput: "12.0 张/秒", destination: "照片 · imports/\(shootName)", startedAt: now.addingTimeInterval(-3), endedAt: now),
        ]
    }

    private func finishRun(success: Bool, headline: String, error: String?) {
        isRunning = false
        isFinished = true
        runSucceeded = success
        statusHeadline = headline
        errorMessage = error
        timerTask?.cancel()
        powerAssertion.release()
        if !success, let idx = stages.firstIndex(where: { $0.state == .running }) {
            stages[idx].state = cancelToken.isCancelled ? .cancelled : .failed
            stages[idx].endedAt = Date()
            if let error { stages[idx].detail = error }
        }
    }

    private func updateStage(
        _ id: PipelineStageID,
        state: StageState,
        done: Int,
        total: Int,
        detail: String,
        throughput: String = "",
        destination: String? = nil
    ) {
        guard let idx = stages.firstIndex(where: { $0.stage == id }) else { return }
        let now = Date()
        var current = stages[idx]
        if current.startedAt == nil && state != .pending && state != .skipped {
            current.startedAt = now
        }
        if state == .done || state == .warning || state == .failed || state == .cancelled {
            current.endedAt = now
        }
        current.state = state
        current.done = done
        current.total = total
        current.detail = detail
        current.throughput = throughput
        if let destination { current.destination = destination }
        stages[idx] = current
        if state == .running {
            statusHeadline = "正在处理 · \(id.title)"
        }
    }

    private nonisolated func executeAll(
        cfg: LucidaConfig,
        proj: ProjectContext?,
        session: LightroomSessionInfo?,
        ipc: LightroomIPC?,
        gpxPath: String,
        denoisedDirPath: String,
        finalDirPath: String,
        customIIDPath: String,
        cancelToken: CancelToken,
        exifPool: ExifToolPool
    ) async throws {
        let selectedURLs: [URL] = session?.selectedPhotos.map(\.url) ?? []
        let resolvedDenoisedDir: URL? = !denoisedDirPath.isEmpty ? URL(fileURLWithPath: denoisedDirPath) : proj?.denoisedDir
        let resolvedFinalDir: URL? = !finalDirPath.isEmpty ? URL(fileURLWithPath: finalDirPath) : proj?.finalDir
        let existingDeliverablesDir: URL? = {
            if let f = resolvedFinalDir, FileManager.default.fileExists(atPath: f.path) { return f }
            return proj?.existingDeliverableDir ?? resolvedFinalDir
        }()

        var updatedGPSSources = Set<String>()
        var freshlyDenoisedDNGs: [URL]? = nil
        var exportedHeics: [URL]? = nil
        var importReceipt: PhotosImporter.ImportReceipt? = nil

        // 01 定位标签
        if cfg.geotagEnabled, let proj {
            let track = URL(fileURLWithPath: gpxPath)
            guard !gpxPath.isEmpty, FileManager.default.fileExists(atPath: track.path) else {
                throw LucidaError("找不到有效的 GPX 轨迹文件：\(gpxPath)")
            }
            let targets: [URL] = (cfg.geotagScope == .selected && !selectedURLs.isEmpty)
                ? selectedURLs
                : ProjectResolver.scanProjectRawPhotos(in: proj.shootRoot)
            guard !targets.isEmpty else { throw LucidaError("定位范围内没有找到照片文件。") }

            await MainActor.run {
                self.updateStage(.geotag, state: .running, done: 0, total: targets.count, detail: "正在匹配 \(track.lastPathComponent)…")
            }

            let t0 = Date()
            let res = try exifPool.applyGeotag(files: targets, gpxURL: track, timezone: cfg.timezone) { done, total, tagged, unmatched in
                let dt = max(0.2, Date().timeIntervalSince(t0))
                let rate = String(format: "%.1f 张/秒", Double(done) / dt)
                Task { @MainActor in
                    self.updateStage(.geotag, state: .running, done: done, total: total, detail: "已写入 \(tagged) 张 · 未匹配 \(unmatched) 张", throughput: rate)
                }
            }
            updatedGPSSources = Set(res.locations.keys)
            if let ipc, !res.locations.isEmpty {
                try ipc.requestSetGPS(locations: res.locations)
            }
            let state: StageState = res.unmatched > 0 ? .warning : .done
            await MainActor.run {
                self.updateStage(.geotag, state: state, done: targets.count, total: targets.count, detail: "已写入 \(res.tagged) 张 · 未匹配 \(res.unmatched) 张")
            }
        }

        // 02 智能降噪（光学矫正永久锁定关闭）
        if cfg.denoiseEnabled, let proj, let dngDir = resolvedDenoisedDir {
            let sources = !selectedURLs.isEmpty ? selectedURLs : ProjectResolver.scanProjectRawPhotos(in: proj.cameraDir).filter {
                ProjectResolver.denoiseRawExtensions.contains($0.pathExtension.lowercased())
            }
            guard !sources.isEmpty else { throw LucidaError("没有可供 PureRAW 降噪的 ARW/CR3 原片。") }
            await MainActor.run {
                self.updateStage(.denoise, state: .running, done: 0, total: sources.count, detail: "正在启动 PureRAW 6（\(cfg.denoiseModel.label)）…", destination: dngDir.path)
            }
            let t0 = Date()
            let dngs = try PureRawRunner.runBatch(
                sources: sources,
                denoisedDir: dngDir,
                model: cfg.denoiseModel,
                luminance: cfg.denoiseLuminance,
                details: cfg.denoiseDetails,
                exifPool: exifPool,
                isCancelled: { cancelToken.isCancelled }
            ) { done, total, detail in
                let dt = max(0.5, Date().timeIntervalSince(t0))
                let spd = Double(done) / dt
                let rate = spd >= 1 ? String(format: "%.1f 张/秒", spd) : String(format: "%.1f 秒/张", 1.0 / max(0.01, spd))
                Task { @MainActor in
                    self.updateStage(.denoise, state: .running, done: done, total: total, detail: detail, throughput: rate)
                }
            }
            freshlyDenoisedDNGs = dngs
            await MainActor.run {
                self.updateStage(.denoise, state: .done, done: dngs.count, total: dngs.count, detail: "已生成 \(dngs.count) 张 DNG（光学矫正关闭 + DCP 已嵌入）")
            }
        }

        // 03 导出成片（LR 联机走 4 路 LR + 双 PS + Metal；独立模式走双 PS Camera Raw + Metal）
        if cfg.exportEnabled {
            guard let proj, let outFinalDir = resolvedFinalDir, let dngDir = resolvedDenoisedDir else {
                throw LucidaError("请先指定有效的项目与输出目录。")
            }
            var sourceList = !selectedURLs.isEmpty ? selectedURLs : ProjectResolver.scanProjectRawPhotos(in: proj.cameraDir)
            guard !sourceList.isEmpty else { throw LucidaError("没有可供导出的原片。") }

            var useDenoised = false
            var matchedDNGs: [URL] = []
            if let fresh = freshlyDenoisedDNGs {
                useDenoised = true
                matchedDNGs = fresh
            } else if FileManager.default.fileExists(atPath: dngDir.path) {
                let rawCandidates = sourceList.filter { ProjectResolver.denoiseRawExtensions.contains($0.pathExtension.lowercased()) }
                if !rawCandidates.isEmpty {
                    let (matched, missing) = ProjectResolver.matchByStem(in: dngDir, extension: "dng", sources: rawCandidates)
                    if missing.isEmpty && rawCandidates.count == sourceList.count {
                        useDenoised = true
                        matchedDNGs = matched
                    } else if !matched.isEmpty {
                        if selectedURLs.isEmpty && !cfg.denoiseEnabled {
                            // 独立模式且未勾选重新降噪：自动仅导出 denoised/ 中已存在的降噪片对应原片
                            var matchedSet = Set<String>()
                            for d in matched {
                                matchedSet.insert(ProjectResolver.stripDenoiseSuffix(d.deletingPathExtension().lastPathComponent).lowercased())
                            }
                            let filteredSources = rawCandidates.filter {
                                matchedSet.contains($0.deletingPathExtension().lastPathComponent.lowercased())
                            }
                            let (reMatched, _) = ProjectResolver.matchByStem(in: dngDir, extension: "dng", sources: filteredSources)
                            sourceList = filteredSources
                            matchedDNGs = reMatched
                            useDenoised = true
                        } else {
                            throw LucidaError("DNG 目录已有部分降噪片，但缺少以下 \(missing.count) 张：\n" + missing.prefix(6).joined(separator: "、"))
                        }
                    }
                }
            }

            var exportItems: [RenderPipeline.ExportItem] = []
            for (i, raw) in sourceList.enumerated() {
                let dng = useDenoised ? matchedDNGs[i] : nil
                let stem = (dng ?? raw).deletingPathExtension().lastPathComponent
                let outHeic = outFinalDir.appendingPathComponent("\(stem).heic")
                exportItems.append(RenderPipeline.ExportItem(index: i + 1, sourceRaw: raw, dngURL: dng, outputHeic: outHeic))
            }

            let totalExports = exportItems.count
            let isDenoisedMode = useDenoised
            let connectedLR = (ipc != nil && !selectedURLs.isEmpty)
            await MainActor.run {
                let startDetail = connectedLR
                    ? (isDenoisedMode ? "启动双 PS Camera Raw 原生显影 + 10-bit 直出…" : "启动 LR + 10-bit 硬件 HEIC 直出…")
                    : (isDenoisedMode ? "独立模式 · 启动双 PS Camera Raw 原生直出…" : "独立模式 · 启动 Camera Raw 原片直出…")
                self.updateStage(.exportFinal, state: .running, done: 0, total: totalExports, detail: startDetail, destination: outFinalDir.path)
            }

            let t0 = Date()
            let outputs: [URL]
            if connectedLR, let bridge = ipc {
                outputs = try RenderPipeline.runExport(
                    items: exportItems,
                    useDenoised: useDenoised,
                    colorSpace: cfg.colorSpace,
                    heicQuality: cfg.heicQuality,
                    updatedGPSSources: updatedGPSSources,
                    ipc: bridge,
                    exifPool: exifPool,
                    isCancelled: { cancelToken.isCancelled }
                ) { done, total, detail in
                    let dt = max(0.3, Date().timeIntervalSince(t0))
                    let spd = Double(done) / dt
                    let rate = spd >= 1 ? String(format: "%.1f 张/秒", spd) : String(format: "%.1f 秒/张", 1.0 / max(0.01, spd))
                    Task { @MainActor in
                        self.updateStage(.exportFinal, state: .running, done: done, total: total, detail: detail, throughput: rate)
                    }
                }
            } else {
                outputs = try RenderPipeline.runStandaloneExport(
                    items: exportItems,
                    useDenoised: useDenoised,
                    colorSpace: cfg.colorSpace,
                    heicQuality: cfg.heicQuality,
                    updatedGPSSources: updatedGPSSources,
                    exifPool: exifPool,
                    isCancelled: { cancelToken.isCancelled }
                ) { done, total, detail in
                    let dt = max(0.3, Date().timeIntervalSince(t0))
                    let spd = Double(done) / dt
                    let rate = spd >= 1 ? String(format: "%.1f 张/秒", spd) : String(format: "%.1f 秒/张", 1.0 / max(0.01, spd))
                    Task { @MainActor in
                        self.updateStage(.exportFinal, state: .running, done: done, total: total, detail: detail, throughput: rate)
                    }
                }
            }
            exportedHeics = outputs
            let modeLabel = useDenoised ? "1:1 零畸变降噪成片" : "原片直出成片"
            await MainActor.run {
                self.updateStage(.exportFinal, state: .done, done: outputs.count, total: outputs.count, detail: "\(modeLabel) · 已铸造全新实例 ID")
            }
        }

        // 04 刷新实例 ID（XMP-xmpMM:InstanceID）
        if cfg.refreshInstanceIDEnabled {
            let targets: [URL]
            let destLabel: String
            switch cfg.instanceIDScope {
            case .selectedFinals:
                if let freshlyExported = exportedHeics {
                    await MainActor.run {
                        self.updateStage(.refreshInstanceID, state: .done, done: freshlyExported.count, total: freshlyExported.count, detail: "已在导出阶段为全部 \(freshlyExported.count) 张生成全新唯一实例 ID")
                    }
                    targets = []
                    destLabel = resolvedFinalDir?.path ?? ""
                } else if let dir = existingDeliverablesDir, !selectedURLs.isEmpty {
                    let (matched, missing) = ProjectResolver.matchByStem(in: dir, extension: "heic", sources: selectedURLs)
                    if !missing.isEmpty {
                        throw LucidaError("在 \(dir.lastPathComponent)/ 中缺少 \(missing.count) 张对应成片。")
                    }
                    targets = matched
                    destLabel = dir.path
                } else {
                    throw LucidaError("「当前选片成片」需要 Lightroom 选片，或请切换为「本场全部成片」。")
                }
            case .projectFinals:
                guard let dir = existingDeliverablesDir else { throw LucidaError("未识别当前成片输出目录。") }
                targets = ProjectResolver.scanDeliverables(in: dir, recursive: false)
                destLabel = dir.path
                if targets.isEmpty { throw LucidaError("\(dir.lastPathComponent)/ 目录下没有可刷新的照片或视频。") }
            case .customFolder:
                let dir = URL(fileURLWithPath: customIIDPath)
                targets = ProjectResolver.scanDeliverables(in: dir, recursive: false)
                destLabel = dir.path
                if targets.isEmpty { throw LucidaError("自定义目录下没有找到可刷新的媒体文件。") }
            }

            if !targets.isEmpty {
                await MainActor.run {
                    self.updateStage(.refreshInstanceID, state: .running, done: 0, total: targets.count, detail: "正在并发刷新 \(targets.count) 项实例 ID（保纳秒时间）…", destination: destLabel)
                }
                let t0 = Date()
                let res = try exifPool.refreshInstanceIDs(files: targets) { done, total in
                    let dt = max(0.2, Date().timeIntervalSince(t0))
                    let rate = String(format: "%.1f 项/秒", Double(done) / dt)
                    Task { @MainActor in
                        self.updateStage(.refreshInstanceID, state: .running, done: done, total: total, detail: "已刷新 \(done)/\(total) 项", throughput: rate)
                    }
                }
                await MainActor.run {
                    self.updateStage(.refreshInstanceID, state: .done, done: res.refreshed, total: res.refreshed, detail: "已刷新并核验 \(res.refreshed) 项唯一实例 ID（新旧零重合）")
                }
            }
        }

        // 05 导入照片 + 自动正序归入 imports/YYYYMMDD-场次 相簿
        if cfg.importPhotosEnabled {
            guard let proj, let dir = existingDeliverablesDir else { throw LucidaError("未识别当前场次或成片目录。") }
            let toImport: [URL]
            if let exported = exportedHeics {
                toImport = exported
            } else if !selectedURLs.isEmpty {
                let (matched, missing) = ProjectResolver.matchByStem(in: dir, extension: "heic", sources: selectedURLs)
                if !missing.isEmpty {
                    throw LucidaError("\(dir.lastPathComponent)/ 缺少 \(missing.count) 张对应成片。")
                }
                toImport = matched
            } else {
                toImport = ProjectResolver.scanDeliverables(in: dir, recursive: false)
            }
            guard !toImport.isEmpty else { throw LucidaError("没有可导入苹果「照片」的成片。") }

            await MainActor.run {
                self.updateStage(.importPhotos, state: .running, done: 0, total: toImport.count, detail: "按拍摄时间正序提交 \(toImport.count) 项…")
            }
            let receipt = try await PhotosImporter.importBatch(
                files: toImport,
                shootName: proj.shootName,
                autoAddToImportsAlbum: cfg.autoAddToImportsAlbum,
                exifPool: exifPool
            ) { done, total, detail in
                Task { @MainActor in
                    self.updateStage(.importPhotos, state: .running, done: done, total: total, detail: detail)
                }
            }
            importReceipt = receipt
            await MainActor.run {
                self.updateStage(.importPhotos, state: .done, done: receipt.count, total: receipt.count, detail: receipt.verification.summaryText)
            }
        }

        // 06 监看 iCloud 上云进度
        if cfg.monitorCloudEnabled {
            guard let receipt = importReceipt, !receipt.assetUUIDs.isEmpty else {
                await MainActor.run {
                    self.updateStage(.cloudSync, state: .done, done: 1, total: 1, detail: "本次未触发新导入，已跳过批次上云监看")
                }
                return
            }
            await MainActor.run {
                self.updateStage(.cloudSync, state: .running, done: 0, total: receipt.count, detail: "正在连接 Photos.sqlite 监看本批上云进度…")
            }
            var prevNet = PhotosImporter.samplePhotosNetworkBytesOut()
            var prevTime = Date()
            while !cancelToken.isCancelled {
                let (ready, readyBytes, totalBytes) = try PhotosImporter.queryCloudProgress(uuids: receipt.assetUUIDs)
                let now = Date()
                let curNet = PhotosImporter.samplePhotosNetworkBytesOut()
                let dt = max(0.5, now.timeIntervalSince(prevTime))
                var deltaBytes: Int64 = 0
                for (k, v) in curNet {
                    if let old = prevNet[k], v > old { deltaBytes += (v - old) }
                }
                prevNet = curNet
                prevTime = now
                let speedMB = Double(deltaBytes) / dt / 1_000_000.0
                let sizeStr = String(format: "%.1f / %.1f MB", Double(readyBytes) / 1_000_000.0, Double(totalBytes) / 1_000_000.0)
                let speedStr = speedMB > 0.05 ? String(format: "上行 %.1f MB/s", speedMB) : "等待云端确认"

                await MainActor.run {
                    self.updateStage(.cloudSync, state: ready >= receipt.count ? .done : .running,
                                     done: ready, total: receipt.count,
                                     detail: "已上云 \(ready)/\(receipt.count) 张 · \(sizeStr)",
                                     throughput: ready >= receipt.count ? "全部同步完成" : speedStr)
                }
                if ready >= receipt.count { break }
                try await Task.sleep(nanoseconds: 1_200_000_000)
            }
        }
    }
}
