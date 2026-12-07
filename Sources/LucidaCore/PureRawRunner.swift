import Foundation

/// DxO PureRAW 6 自动化调度器（永久锁定关闭光学/视角矫正，确保 1:1 几何一致）
public enum PureRawRunner {
    public static let domain = "com.dxo.DxO PureRAW 6"
    public static let appCandidates = [
        "/Applications/PureRAW 6/DxO PureRAW 6.app",
        "/Applications/DxO PureRAW 6.app",
    ]
    public static let opticalCorrectionKeys = [
        "LensSoftnessActivatedValue",
        "LensDistortionActivatedValue",
        "VignettingSavedValue",
        "ChromaticAberrationSavedValue",
    ]

    public static func locateApp() throws -> (appURL: URL, execURL: URL) {
        let fm = FileManager.default
        for path in appCandidates {
            let url = URL(fileURLWithPath: path)
            let plistURL = url.appendingPathComponent("Contents/Info.plist")
            if let data = try? Data(contentsOf: plistURL),
               let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
               let exec = info["CFBundleExecutable"] as? String {
                let execURL = url.appendingPathComponent("Contents/MacOS/\(exec)")
                if fm.isExecutableFile(atPath: execURL.path) {
                    return (url, execURL)
                }
            }
        }
        throw LucidaError("未找到 DxO PureRAW 6，请确认已安装在 /Applications/PureRAW 6/。")
    }

    public static func isRunning() -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-x", "PureRAWv6"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        return p.terminationStatus == 0
    }

    private static func dngOutputVariant() -> Data {
        var payload = Data("@Variant(".utf8)
        var typeID = UInt32(127).bigEndian
        let name = Data("QSet<DxO::ExportType>\0".utf8)
        var nameLen = UInt32(name.count).bigEndian
        var count = UInt32(1).bigEndian
        var enumVal = UInt32(2).bigEndian
        payload.append(Data(bytes: &typeID, count: 4))
        payload.append(Data(bytes: &nameLen, count: 4))
        payload.append(name)
        payload.append(Data(bytes: &count, count: 4))
        payload.append(Data(bytes: &enumVal, count: 4))
        payload.append(Data(")".utf8))
        return payload
    }

    private static func runCommand(_ exe: String, _ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        // 必须在 waitUntilExit 前并发读尽 stdout/stderr，避免 >64KB 管道写满死锁
        var outData = Data()
        var errData = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outData = out.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.wait()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(data: errData, encoding: .utf8) ?? ""
            throw LucidaError("\(URL(fileURLWithPath: exe).lastPathComponent) 失败：\(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return outData
    }

    /// 批量降噪并输出至 denoisedDir，完成后同步 .acr (DNG\0) 与原厂 .dcp 色彩表，并完整恢复 PureRAW 原偏好设置
    public static func runBatch(
        sources: [URL],
        denoisedDir: URL,
        model: DenoiseModel,
        luminance: Int,
        details: Int,
        exifPool: ExifToolPool,
        isCancelled: @escaping () -> Bool,
        progress: @escaping (Int, Int, String) -> Void
    ) throws -> [URL] {
        guard !sources.isEmpty else { return [] }
        for src in sources {
            let ext = src.pathExtension.lowercased()
            if ext == "dng" {
                throw LucidaError("选中的 \(src.lastPathComponent) 已是 DNG，请取消勾选降噪直接导出。")
            }
            guard ProjectResolver.denoiseRawExtensions.contains(ext) else {
                throw LucidaError("PureRAW 降噪仅支持索尼 ARW / 佳能 CR3：\(src.lastPathComponent)")
            }
        }
        if isRunning() {
            throw LucidaError("检测到 DxO PureRAW 6 正在运行，请先退出它再开始批量降噪。")
        }

        let (appURL, execURL) = try locateApp()
        let fm = FileManager.default
        try fm.createDirectory(at: denoisedDir, withIntermediateDirectories: true)

        // 读取安装版 PureRAW 6 官方预设模板（精确匹配所选模型的 DNG 模板）
        let factoryPresetsURL = appURL.appendingPathComponent("Contents/Resources/ProcessingPresets.json")
        guard let factoryData = try? Data(contentsOf: factoryPresetsURL),
              let factoryList = try? JSONSerialization.jsonObject(with: factoryData) as? [[String: Any]],
              let factoryTemplate = factoryList.first(where: {
                  ($0["ProcessingTypedValue"] as? Int) == model.dxoEnumValue
                  && ($0["name"] as? String) == "\(model.label) - DNG"
                  && ($0["DngOutputFormat"] as? Bool) == true
              }) else {
            throw LucidaError("无法从已安装的 PureRAW 6 读取 \(model.label) - DNG 官方预设模板。")
        }

        let jobTag = UUID().uuidString.prefix(8)
        let scratch = denoisedDir.appendingPathComponent(".lucida-dxo-\(jobTag)", isDirectory: true)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)

        // 1. 导出并备份用户现有 PureRAW 偏好设置与预设文件
        let origPlistData = try runCommand("/usr/bin/defaults", ["export", domain, "-"])
        guard var prefs = try PropertyListSerialization.propertyList(from: origPlistData, format: nil) as? [String: Any] else {
            throw LucidaError("无法解析 PureRAW 6 偏好设置，请先手动打开并正常退出一次 PureRAW 6。")
        }

        let dxoSupport = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/DxO_Labs/DxO PureRAW 6")
        let presetsPath = URL(fileURLWithPath: (prefs["ProcessingPresets/PathToFileProcessingPresets"] as? String) ?? dxoSupport.appendingPathComponent("ProcessingPresets.json").path)
        let renamingPath = URL(fileURLWithPath: (prefs["RenamingPresets/PathToFileRenamingPresets"] as? String) ?? dxoSupport.appendingPathComponent("RenamingPresets.json").path)

        let origPresetsData = try? Data(contentsOf: presetsPath)
        let origRenamingData = try? Data(contentsOf: renamingPath)

        // 2. 注入临时 Lucida 专属预设（强制关闭全部光学矫正！）
        let tmpBackupPlist = scratch.appendingPathComponent("backup.plist")
        let tmpPreparedPlist = scratch.appendingPathComponent("prepared.plist")
        try origPlistData.write(to: tmpBackupPlist)

        var activeProc: Process? = nil
        defer {
            // 确保 PureRAWv6 完全退出后再恢复偏好，防止退出刷盘覆盖还原结果
            if let p = activeProc, p.isRunning {
                p.terminate()
                p.waitUntilExit()
            }
            for _ in 0..<25 where isRunning() {
                Thread.sleep(forTimeInterval: 0.2)
            }
            if let d = origPresetsData { try? d.write(to: presetsPath, options: .atomic) }
            if let d = origRenamingData { try? d.write(to: renamingPath, options: .atomic) }
            else { try? fm.removeItem(at: renamingPath) }
            _ = try? runCommand("/usr/bin/defaults", ["import", domain, tmpBackupPlist.path])
            try? fm.removeItem(at: scratch)
        }

        let defaultRenamingPresets: [[String: Any]] = [
            ["DisplayedName": "Date(YYYYMMDD)-File Name", "IsDefault": true, "Pattern": "<tag_dateYYYYMMDD>-<tag_filename>"],
            ["DisplayedName": "File Name-Sequence(001)", "IsDefault": true, "Pattern": "<tag_filename>-<tag_sequence001>"],
            ["DisplayedName": "File Name-Processing Method", "IsDefault": true, "Pattern": "<tag_filename>-<tag_processingMethod>"],
            ["DisplayedName": "File Name-Date(YYYYMMDD)-Processing Method", "IsDefault": true, "Pattern": "<tag_filename>-<tag_dateYYYYMMDD>-<tag_processingMethod>"],
        ]
        var renamingList: [[String: Any]] = defaultRenamingPresets
        if let d = origRenamingData, let parsed = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
            renamingList = parsed
        }
        let renamingName = "Lucida - \(model.label) - File Name"
        let wantedRenaming: [String: Any] = [
            "DisplayedName": renamingName,
            "IsDefault": false,
            "Pattern": "<tag_filename>\(model.filenameSuffix)",
        ]
        let renamingIndex: Int
        if let idx = renamingList.firstIndex(where: { ($0["DisplayedName"] as? String) == renamingName }) {
            renamingList[idx] = wantedRenaming
            renamingIndex = idx
        } else {
            renamingIndex = renamingList.count
            renamingList.append(wantedRenaming)
        }
        try fm.createDirectory(at: renamingPath.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: renamingList, options: [.prettyPrinted]).write(to: renamingPath, options: .atomic)

        var presetList: [[String: Any]] = []
        if let d = origPresetsData, let parsed = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] {
            presetList = parsed
        }
        guard !presetList.isEmpty else {
            throw LucidaError("PureRAW 用户预设文件为空，请先打开 PureRAW 6 处理选项并正常退出一次。")
        }

        let presetName = "Lucida - \(model.label) - DNG"
        let maxID = presetList.compactMap { $0["id"] as? Int }.max() ?? 1000000
        let lastID = max(1000000, (prefs["ProcessingPresetsLastId"] as? Int) ?? maxID, maxID)
        var template = factoryTemplate
        template["ProcessingTypedValue"] = model.dxoEnumValue
        template["LuminanceValue"] = luminance
        template["NoiseModelValue"] = details
        template["CustomDestinationFolderActivatedValue"] = true
        template["CustomDestinationFolderValue"] = scratch.path
        template["SubfolderActivatedValue"] = false
        template["SubfolderValue"] = ""
        template["DngOutputFormat"] = true
        template["TiffOutputFormat"] = false
        template["JpegOutputFormat"] = false
        template["SmartObjectFormat"] = false
        template["ExportToApplicationActivatedValue"] = false
        template["FileRenamingActivatedValue"] = true
        template["FileRenamingPatternValue"] = renamingIndex
        // 永久锁死关闭光学畸变/暗角/锐度/色差矫正，由 Lightroom 原厂 LCP 单次精准处理
        for key in opticalCorrectionKeys { template[key] = false }
        template["DustRemovalActivatedValue"] = false
        template["SmartLightingSavedValue"] = false
        template["isDefault"] = false
        template["isCustom"] = true
        template["name"] = presetName

        let presetIndex: Int
        let presetID: Int
        if let idx = presetList.firstIndex(where: { ($0["name"] as? String) == presetName }) {
            presetID = (presetList[idx]["id"] as? Int) ?? (lastID + 1)
            template["id"] = presetID
            presetList[idx] = template
            presetIndex = idx
        } else {
            presetID = lastID + 1
            template["id"] = presetID
            presetIndex = presetList.count
            presetList.append(template)
        }
        try JSONSerialization.data(withJSONObject: presetList, options: [.prettyPrinted]).write(to: presetsPath, options: .atomic)

        prefs["ProcessingOptionDefault"] = model.dxoEnumValue
        prefs["LuminanceSavedValue"] = luminance
        prefs["DefaultOutputFormat"] = dngOutputVariant()
        prefs["useCustomDestinationFolder"] = true
        prefs["customDestinationFolder"] = scratch.path
        prefs["useOutputSubfolder"] = false
        prefs["destinationSubfolderName"] = ""
        for key in opticalCorrectionKeys { prefs[key] = false }
        prefs["DustRemovalChecked"] = false
        prefs["selectedDeviceId"] = "ANE + GPU (Parallel)"
        prefs["ProcessingPresetsDefaultIndex"] = presetIndex
        prefs["ProcessingPresetsLastId"] = max(lastID, presetID)
        prefs["FileRenamingPresetsIndex"] = renamingIndex + 1

        let preparedData = try PropertyListSerialization.data(fromPropertyList: prefs, format: .binary, options: 0)
        try preparedData.write(to: tmpPreparedPlist)
        _ = try runCommand("/usr/bin/defaults", ["import", domain, tmpPreparedPlist.path])

        // 3. 启动 PureRAW 批量引擎并流式接收完成文件
        let batchFile = scratch.appendingPathComponent("batch.txt")
        try (sources.map(\.path).joined(separator: "\n") + "\n").write(to: batchFile, atomically: true, encoding: .utf8)

        let logFile = scratch.appendingPathComponent("pureraw.log")
        fm.createFile(atPath: logFile.path, contents: nil)
        let logHandle = try FileHandle(forWritingTo: logFile)

        let proc = Process()
        proc.executableURL = execURL
        proc.arguments = ["--preset-name=PureRawPresetLastUsed", "--batch-file=\(batchFile.path)"]
        proc.standardOutput = logHandle
        proc.standardError = logHandle
        activeProc = proc
        try proc.run()

        var pending: [URL: (source: URL, dest: URL)] = [:]
        var orderedOutputs: [URL] = []
        for src in sources {
            let name = src.deletingPathExtension().lastPathComponent + model.filenameSuffix + ".dng"
            let tmpDst = scratch.appendingPathComponent(name)
            let finalDst = denoisedDir.appendingPathComponent(name)
            pending[tmpDst] = (src, finalDst)
            orderedOutputs.append(finalDst)
        }

        var done = 0
        var lastActivity = Date()
        var exitedAt: Date?

        while !pending.isEmpty {
            if isCancelled() {
                if proc.isRunning { proc.terminate() }
                throw LucidaError("已停止 PureRAW 降噪。")
            }
            let finished = !proc.isRunning && !isRunning()
            if finished && exitedAt == nil { exitedAt = Date() }

            for (tmpURL, pair) in Array(pending) {
                guard let attrs = try? fm.attributesOfItem(atPath: tmpURL.path),
                      let sz = attrs[.size] as? NSNumber, sz.int64Value > 65536 else { continue }
                if !finished {
                    if let mtime = attrs[.modificationDate] as? Date, Date().timeIntervalSince(mtime) < 0.7 {
                        continue
                    }
                    // 检查文件是否已写完关闭
                    let lsof = Process()
                    lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
                    lsof.arguments = ["-t", tmpURL.path]
                    lsof.standardOutput = FileHandle.nullDevice
                    lsof.standardError = FileHandle.nullDevice
                    try? lsof.run()
                    lsof.waitUntilExit()
                    if lsof.terminationStatus == 0 { continue }
                }

                if fm.fileExists(atPath: pair.dest.path) {
                    try fm.removeItem(at: pair.dest)
                }
                try fm.moveItem(at: tmpURL, to: pair.dest)
                _ = try? DngAdapter.syncAcr(from: pair.source, toDng: pair.dest)
                DngAdapter.markNoOpticalCorrections(inDng: pair.dest, pool: exifPool)

                pending.removeValue(forKey: tmpURL)
                done += 1
                lastActivity = Date()
                progress(done, sources.count, "已完成 \(done)/\(sources.count) 张（\(pair.dest.lastPathComponent)）")
            }

            if !pending.isEmpty {
                if Date().timeIntervalSince(lastActivity) > 600 || (exitedAt != nil && Date().timeIntervalSince(exitedAt!) > 6) {
                    let missingName = pending.keys.first?.lastPathComponent ?? ""
                    throw LucidaError("PureRAW 未能生成 \(missingName)")
                }
                Thread.sleep(forTimeInterval: 0.4)
            }
        }

        if proc.isRunning { proc.waitUntilExit() }
        try? logHandle.close()
        return orderedOutputs
    }
}
