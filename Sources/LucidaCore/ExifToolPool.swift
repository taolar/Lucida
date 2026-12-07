import Foundation

/// 单个常驻 exiftool -stay_open True 守护进程
public final class ExifToolWorker {
    public static let defaultExecutable = "/opt/homebrew/bin/exiftool"

    private let executable: String
    private let lock = NSLock()
    private let errLock = NSLock()
    private var process: Process?
    private var stdinPipe: Pipe?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var lastStderrBuffer = Data()
    private var seq: Int = 0

    public init(executable: String = ExifToolWorker.defaultExecutable) {
        self.executable = executable
    }

    private func startLocked() throws {
        stopLocked()
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw LucidaError("找不到 ExifTool：\(executable)")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = ["-charset", "filename=UTF8", "-stay_open", "True", "-@", "-"]
        let inP = Pipe(), outP = Pipe(), errP = Pipe()
        proc.standardInput = inP
        proc.standardOutput = outP
        proc.standardError = errP
        // 异步排空 stderr 管道，彻底杜绝大批量处理时 64KB 管道写满死锁
        errP.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty, let self else { return }
            self.errLock.lock()
            self.lastStderrBuffer.append(chunk)
            if self.lastStderrBuffer.count > 8192 {
                self.lastStderrBuffer.removeFirst(self.lastStderrBuffer.count - 8192)
            }
            self.errLock.unlock()
        }
        try proc.run()
        self.process = proc
        self.stdinPipe = inP
        self.stdoutPipe = outP
        self.stderrPipe = errP
    }

    private func stopLocked() {
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        if let proc = process, proc.isRunning {
            if let fh = stdinPipe?.fileHandleForWriting {
                try? fh.write(contentsOf: Data("-stay_open\nFalse\n".utf8))
            }
            proc.terminate()
        }
        process = nil
        stdinPipe = nil
        stdoutPipe = nil
        stderrPipe = nil
    }

    public func execute(_ args: [String]) throws -> Data {
        lock.lock()
        defer { lock.unlock() }
        for attempt in 0..<2 {
            do {
                if process == nil || process?.isRunning == false {
                    try startLocked()
                }
                seq += 1
                let reqID = seq
                let payload = (args + ["-execute\(reqID)"]).joined(separator: "\n") + "\n"
                guard let inHandle = stdinPipe?.fileHandleForWriting,
                      let outHandle = stdoutPipe?.fileHandleForReading else {
                    throw LucidaError("ExifTool 管道不可用")
                }
                try inHandle.write(contentsOf: Data(payload.utf8))
                let marker = Data("{ready\(reqID)}".utf8)
                var buffer = Data()
                while true {
                    let chunk = outHandle.availableData
                    if chunk.isEmpty {
                        throw LucidaError("ExifTool 守护进程意外退出")
                    }
                    buffer.append(chunk)
                    if let range = buffer.range(of: marker) {
                        return buffer.subdata(in: 0..<range.lowerBound)
                    }
                }
            } catch {
                stopLocked()
                if attempt == 1 { throw error }
            }
        }
        return Data()
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        stopLocked()
    }

    deinit {
        close()
    }
}

/// 高并发 ExifTool 进程池（支持 GPS、InstanceID 刷新、EXIF 完整迁移）
public final class ExifToolPool {
    private let workers: [ExifToolWorker]
    private let semaphore: DispatchSemaphore
    private let queueLock = NSLock()
    private var available: [ExifToolWorker]

    public init(size: Int = 4, executable: String = ExifToolWorker.defaultExecutable) {
        let count = max(1, size)
        let list = (0..<count).map { _ in ExifToolWorker(executable: executable) }
        self.workers = list
        self.available = list
        self.semaphore = DispatchSemaphore(value: count)
    }

    public func withWorker<T>(_ body: (ExifToolWorker) throws -> T) throws -> T {
        semaphore.wait()
        queueLock.lock()
        let worker = available.removeLast()
        queueLock.unlock()
        defer {
            queueLock.lock()
            available.append(worker)
            queueLock.unlock()
            semaphore.signal()
        }
        return try body(worker)
    }

    public func closeAll() {
        for w in workers { w.close() }
    }

    deinit {
        closeAll()
    }

    /// 批量读取指定标签（返回 path -> json 字典）
    public func readTags(files: [URL], tags: [String]) throws -> [String: [String: Any]] {
        guard !files.isEmpty else { return [:] }
        var out: [String: [String: Any]] = [:]
        let chunkSize = 120
        for start in stride(from: 0, to: files.count, by: chunkSize) {
            let batch = Array(files[start..<min(start + chunkSize, files.count)])
            let args = ["-j", "-n", "-a", "-G1"] + tags.map { "-\($0)" } + batch.map(\.path)
            let data = try withWorker { try $0.execute(args) }
            guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
                continue
            }
            for item in arr {
                if let src = item["SourceFile"] as? String {
                    out[src] = item
                }
            }
        }
        return out
    }

    /// 快速预检一批照片的 GPS 状态
    public func precheckGPS(files: [URL]) throws -> (tagged: Int, missing: Int) {
        let meta = try readTags(files: files, tags: ["GPSLatitude", "GPSLongitude"])
        var tagged = 0
        var missing = 0
        for f in files {
            let rec = meta[f.path] ?? [:]
            if hasValidGPS(rec) { tagged += 1 } else { missing += 1 }
        }
        return (tagged, missing)
    }

    public func hasValidGPS(_ record: [String: Any]) -> Bool {
        var lat: Double?
        var lon: Double?
        for (k, v) in record {
            let tag = k.components(separatedBy: ":").last ?? k
            if tag == "GPSLatitude", let d = doubleValue(v), (-90...90).contains(d) { lat = d }
            if tag == "GPSLongitude", let d = doubleValue(v), (-180...180).contains(d) { lon = d }
        }
        if let la = lat, let lo = lon, !(abs(la) < 1e-9 && abs(lo) < 1e-9) {
            return true
        }
        return false
    }

    private func doubleValue(_ v: Any) -> Double? {
        if let d = v as? Double { return d.isFinite ? d : nil }
        if let n = v as? NSNumber { return n.doubleValue.isFinite ? n.doubleValue : nil }
        if let s = v as? String, let d = Double(s) { return d.isFinite ? d : nil }
        return nil
    }

    /// 写入 GPX 轨迹并同步 XMP 侧车，返回成功写入的坐标字典
    public func applyGeotag(
        files: [URL],
        gpxURL: URL,
        timezone: String,
        progress: @escaping (Int, Int, Int, Int) -> Void
    ) throws -> (tagged: Int, unmatched: Int, locations: [String: (lat: Double, lon: Double)]) {
        guard !files.isEmpty else { return (0, 0, [:]) }
        let chunkSize = 12
        let chunks: [[URL]] = stride(from: 0, to: files.count, by: chunkSize).map {
            Array(files[$0..<min($0 + chunkSize, files.count)])
        }

        let lock = NSLock()
        var doneCount = 0
        var taggedFiles: [URL] = []
        var unmatchedCount = 0
        var firstError: Error?

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "io.github.taolar.Lucida.geotag", attributes: .concurrent)
        let concurrency = DispatchSemaphore(value: max(2, workers.count))

        for chunk in chunks {
            concurrency.wait()
            group.enter()
            queue.async {
                defer {
                    concurrency.signal()
                    group.leave()
                }
                do {
                    let cmd = [
                        "-overwrite_original", "-P",
                        "-geotag", gpxURL.path,
                        "-geotime<${DateTimeOriginal}\(timezone)"
                    ] + chunk.map(\.path)
                    _ = try self.withWorker { try $0.execute(cmd) }

                    // 读回实际写入的 GPS 坐标以精确判定匹配与否
                    let meta = try self.readTags(files: chunk, tags: ["GPSLatitude", "GPSLongitude"])
                    var localTagged: [URL] = []
                    var localUnmatched = 0
                    for f in chunk {
                        if self.hasValidGPS(meta[f.path] ?? [:]) {
                            localTagged.append(f)
                            // 同步写入同目录 .xmp 侧车
                            if let sidecar = DngAdapter.sidecar(for: f, ext: ".xmp") {
                                _ = try self.withWorker {
                                    try $0.execute([
                                        "-overwrite_original", "-P",
                                        "-TagsFromFile", f.path,
                                        "-XMP-exif:GPSLatitude<Composite:GPSLatitude",
                                        "-XMP-exif:GPSLongitude<Composite:GPSLongitude",
                                        "-XMP-exif:GPSAltitude<GPSAltitude",
                                        "-XMP-exif:GPSAltitudeRef<GPSAltitudeRef",
                                        sidecar.path
                                    ])
                                }
                            }
                        } else {
                            localUnmatched += 1
                        }
                    }

                    lock.lock()
                    taggedFiles.append(contentsOf: localTagged)
                    unmatchedCount += localUnmatched
                    doneCount += chunk.count
                    let d = doneCount, t = taggedFiles.count, u = unmatchedCount
                    lock.unlock()
                    progress(d, files.count, t, u)
                } catch {
                    lock.lock()
                    if firstError == nil { firstError = error }
                    lock.unlock()
                }
            }
        }
        group.wait()
        if let err = firstError { throw err }

        // 收集成功写入的精确经纬度用于回写 Lightroom 目录
        var locations: [String: (lat: Double, lon: Double)] = [:]
        if !taggedFiles.isEmpty {
            let meta = try readTags(files: taggedFiles, tags: ["Composite:GPSLatitude", "Composite:GPSLongitude", "XMP-exif:GPSLatitude", "XMP-exif:GPSLongitude"])
            for f in taggedFiles {
                guard let rec = meta[f.path] else { continue }
                let lat = doubleValue(rec["Composite:GPSLatitude"] as Any) ?? doubleValue(rec["XMP-exif:GPSLatitude"] as Any)
                let lon = doubleValue(rec["Composite:GPSLongitude"] as Any) ?? doubleValue(rec["XMP-exif:GPSLongitude"] as Any)
                if let la = lat, let lo = lon {
                    locations[f.path] = (la, lo)
                }
            }
        }
        return (taggedFiles.count, unmatchedCount, locations)
    }

    /// 完整复制原片 EXIF/GPS/MakerNotes/XMP 到 HEIC，并强制生成全新唯一 XMP-xmpMM:InstanceID
    public func copyMetadataAndMintInstanceID(
        toHeic heicURL: URL,
        sourceRaw: URL,
        xmpCarrier: URL?,
        fromDng: Bool,
        srcTiff: URL?,
        updatedGPS: Bool
    ) throws -> String {
        let newIID = "xmp.iid:\(UUID().uuidString.lowercased())"
        var args = ["-overwrite_original"]
        if fromDng {
            args += [
                "-TagsFromFile", sourceRaw.path,
                "-ExifIFD:all", "-GPS:all", "-MakerNotes",
                "-IFD0:Make", "-IFD0:Model", "-IFD0:Artist", "-IFD0:Copyright",
                "--ColorSpace", "--ExifImageWidth", "--ExifImageHeight", "--Orientation",
            ]
            let sidecar = (xmpCarrier.flatMap { DngAdapter.sidecar(for: $0, ext: ".xmp") })
                ?? DngAdapter.sidecar(for: sourceRaw, ext: ".xmp")
            if let side = sidecar {
                args += [
                    "-TagsFromFile", side.path,
                    "-XMP-dc:all", "-XMP-iptcCore:all", "-XMP-iptcExt:all",
                    "-XMP-photoshop:all", "-XMP-xmpRights:all", "-XMP-aux:all",
                    "-XMP-xmp:CreateDate", "-XMP-xmp:Rating", "-XMP-xmp:Label", "-XMP-lr:HierarchicalSubject",
                    "-XMP-exif:GPSLatitude", "-XMP-exif:GPSLongitude", "-XMP-exif:GPSAltitude",
                    "-GPSLatitude<XMP-exif:GPSLatitude", "-GPSLongitude<XMP-exif:GPSLongitude",
                    "-GPSLatitudeRef<XMP-exif:GPSLatitude", "-GPSLongitudeRef<XMP-exif:GPSLongitude",
                ]
            }
        } else if let tiff = srcTiff {
            args += [
                "-TagsFromFile", tiff.path,
                "-all:all", "--Orientation", "--ColorSpace",
                "--ExifImageWidth", "--ExifImageHeight",
                "--BitsPerSample", "--Compression", "--PhotometricInterpretation",
                "--SamplesPerPixel", "--PlanarConfiguration", "--StripOffsets",
                "--RowsPerStrip", "--StripByteCounts", "--ImageWidth", "--ImageHeight",
            ]
        }
        if updatedGPS {
            args += [
                "-TagsFromFile", sourceRaw.path, "-GPS:all",
                "-XMP-exif:GPSLatitude<Composite:GPSLatitude",
                "-XMP-exif:GPSLongitude<Composite:GPSLongitude",
            ]
        }
        // 每次新成片均铸造全新唯一 InstanceID，杜绝苹果「照片」归并旧导入批次
        args += ["-XMP-xmpMM:InstanceID=\(newIID)", heicURL.path]
        _ = try withWorker { try $0.execute(args) }
        return newIID
    }

    /// 并发刷新一批媒体文件的 XMP-xmpMM:InstanceID（保留原纳秒 mtime 并执行新旧零重合核验）
    public func refreshInstanceIDs(
        files: [URL],
        progress: @escaping (Int, Int) -> Void
    ) throws -> (refreshed: Int, uniqueVerified: Bool) {
        guard !files.isEmpty else { return (0, true) }

        // 1. 刷前读取旧 InstanceID 与精确纳秒级 mtime
        let beforeMeta = try readTags(files: files, tags: ["XMP-xmpMM:InstanceID"])
        var oldIDs = Set<String>()
        var savedTimes: [URL: timespec] = [:]
        for f in files {
            if let rec = beforeMeta[f.path], let old = rec["XMP-xmpMM:InstanceID"] as? String, !old.isEmpty {
                oldIDs.insert(old)
            }
            var st = stat()
            if stat(f.path, &st) == 0 {
                savedTimes[f] = st.st_mtimespec
            }
        }

        // 2. 并发刷入全新 UUID4 InstanceID（带 -P 保修改时间，并显式恢复纳秒级 mtime）
        let lock = NSLock()
        var done = 0
        var assigned: [String: String] = [:]
        var firstError: Error?

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "io.github.taolar.Lucida.refreshIID", attributes: .concurrent)
        let sem = DispatchSemaphore(value: max(2, workers.count))

        for file in files {
            sem.wait()
            group.enter()
            queue.async {
                defer {
                    sem.signal()
                    group.leave()
                }
                do {
                    let newIID = "xmp.iid:\(UUID().uuidString.lowercased())"
                    _ = try self.withWorker {
                        try $0.execute([
                            "-q", "-overwrite_original", "-P",
                            "-XMP-xmpMM:InstanceID=\(newIID)",
                            file.path
                        ])
                    }
                    // 精确恢复纳秒级 mtime，确保文件排序 0 变化
                    if let mtime = savedTimes[file] {
                        var times = [mtime, mtime]
                        file.path.withCString { cPath in
                            _ = utimensat(AT_FDCWD, cPath, &times, 0)
                        }
                    }
                    lock.lock()
                    assigned[file.path] = newIID
                    done += 1
                    let d = done
                    lock.unlock()
                    progress(d, files.count)
                } catch {
                    lock.lock()
                    if firstError == nil { firstError = error }
                    lock.unlock()
                }
            }
        }
        group.wait()
        if let err = firstError { throw err }

        // 3. 刷后读回全量核验：100% 唯一、100% 落盘一致、与旧 ID 零重合
        let afterMeta = try readTags(files: files, tags: ["XMP-xmpMM:InstanceID"])
        var newIDs = Set<String>()
        for f in files {
            guard let actual = afterMeta[f.path]?["XMP-xmpMM:InstanceID"] as? String,
                  actual == assigned[f.path],
                  !oldIDs.contains(actual) else {
                throw LucidaError("实例 ID 核验失败：\(f.lastPathComponent)")
            }
            newIDs.insert(actual)
        }
        guard newIDs.count == files.count else {
            throw LucidaError("实例 ID 唯一性核验失败（\(newIDs.count)/\(files.count)）")
        }
        return (files.count, true)
    }
}
