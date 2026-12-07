import Foundation

/// 专属于 CreatingVault / CreatingVaultCache 规范的智能场次与目录解析器
public enum ProjectResolver {
    public static let knownCameraFolders: Set<String> = [
        "a7r6", "a7r5", "a7m4", "r62", "r5", "action6", "action5",
        "mini5pro", "mini4pro", "pocket3", "iphone", "dji", "gopro", "insta360", "sony", "canon"
    ]

    public static let excludedSubfolders: Set<String> = [
        "denoised", "heic", "final", "_final", "gemini辅助导入", "photos-selection", "photos-import", "render"
    ]

    public static let rawExtensions: Set<String> = [
        "arw", "cr3", "cr2", "nef", "dng", "raf", "orf", "rw2", "pef", "srw"
    ]

    public static let denoiseRawExtensions: Set<String> = ["arw", "cr3"]

    public static let photoExtensions: Set<String> = [
        "arw", "cr3", "cr2", "nef", "dng", "raf", "orf", "rw2", "jpg", "jpeg", "heic", "heif", "tif", "tiff"
    ]

    public static let deliverableExtensions: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "mp4", "mov", "m4v"
    ]

    private static let shootDateRegex = try! NSRegularExpression(pattern: #"^\d{8}-.+"#)

    public static func isShootFolderName(_ name: String) -> Bool {
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        return shootDateRegex.firstMatch(in: name, range: range) != nil
    }

    /// 从任意原片路径或目录向上解析出 (场次根目录, 器材目录)
    public static func resolve(from path: URL) -> ProjectContext {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let exists = fm.fileExists(atPath: path.path, isDirectory: &isDir)
        let startDir = (exists && isDir.boolValue) ? path.standardizedFileURL : path.deletingLastPathComponent().standardizedFileURL

        var shootRoot = startDir
        var cameraDir = startDir

        // 情况 1：用户拖入或指向的本身就是 YYYYMMDD-场次 根目录
        if isShootFolderName(startDir.lastPathComponent) {
            shootRoot = startDir
            cameraDir = pickPrimaryCameraDir(in: startDir) ?? startDir
        } else {
            // 向上回溯最多 4 层查找 YYYYMMDD-场次 根目录或已知器材目录
            var cursor = startDir
            var found = false
            for _ in 0..<4 {
                let name = cursor.lastPathComponent
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }

                if isShootFolderName(parent.lastPathComponent) {
                    shootRoot = parent
                    cameraDir = excludedSubfolders.contains(name.lowercased()) ? parent : cursor
                    found = true
                    break
                }
                if knownCameraFolders.contains(name.lowercased()) {
                    shootRoot = parent
                    cameraDir = cursor
                    found = true
                    break
                }
                if isShootFolderName(name) {
                    shootRoot = cursor
                    cameraDir = pickPrimaryCameraDir(in: cursor) ?? cursor
                    found = true
                    break
                }
                cursor = parent
            }
            if !found {
                shootRoot = startDir
                cameraDir = startDir
            }
        }

        let gpxFiles = findGpxFiles(in: shootRoot)
        let cameraName = (cameraDir.path == shootRoot.path) ? "根目录" : cameraDir.lastPathComponent
        return ProjectContext(
            shootRoot: shootRoot,
            shootName: shootRoot.lastPathComponent,
            cameraDir: cameraDir,
            cameraName: cameraName,
            denoisedDir: cameraDir.appendingPathComponent("denoised", isDirectory: true),
            finalDir: cameraDir.appendingPathComponent("final", isDirectory: true),
            legacyHeicDir: cameraDir.appendingPathComponent("heic", isDirectory: true),
            detectedGpx: gpxFiles.count == 1 ? gpxFiles.first : gpxFiles.first,
            allGpxFiles: gpxFiles
        )
    }

    private static func pickPrimaryCameraDir(in shootRoot: URL) -> URL? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: shootRoot, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        let subdirs = entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        // 优先主力机身 a7r6，其次其它已知器材目录
        if let a7r6 = subdirs.first(where: { $0.lastPathComponent.lowercased() == "a7r6" }) {
            return a7r6
        }
        if let known = subdirs.first(where: { knownCameraFolders.contains($0.lastPathComponent.lowercased()) }) {
            return known
        }
        return nil
    }

    public static func findGpxFiles(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        return entries
            .filter { $0.pathExtension.lowercased() == "gpx" }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// 扫描本场全部原片（跳过 denoised/final/heic/gemini辅助导入 等输出目录）
    public static func scanProjectRawPhotos(in shootRoot: URL) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: shootRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var results: [URL] = []
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
                  vals.isSymbolicLink != true else { continue }
            if vals.isDirectory == true {
                if excludedSubfolders.contains(url.lastPathComponent.lowercased()) {
                    enumerator.skipDescendants()
                }
                continue
            }
            if vals.isRegularFile == true && photoExtensions.contains(url.pathExtension.lowercased()) {
                results.append(url)
            }
        }
        return results.sorted { $0.path < $1.path }
    }

    /// 扫描指定目录下的成片（照片 + 视频）
    public static func scanDeliverables(in directory: URL, recursive: Bool = false) -> [URL] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else { return [] }
        if !recursive {
            guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
                return []
            }
            return entries
                .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true && deliverableExtensions.contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var out: [URL] = []
        for case let url as URL in enumerator {
            guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  vals.isRegularFile == true, vals.isSymbolicLink != true else { continue }
            if deliverableExtensions.contains(url.pathExtension.lowercased()) {
                out.append(url)
            }
        }
        return out.sorted { $0.path < $1.path }
    }

    private static let dngSuffixRegex = try! NSRegularExpression(
        pattern: #"(?:[ _-]+(?:dxo[ _-]+)?)deep[ _-]*prime[ _-]*(?:xd[0-9]*|[0-9]+)?$"#,
        options: [.caseInsensitive]
    )

    public static func stripDenoiseSuffix(_ stem: String) -> String {
        let range = NSRange(stem.startIndex..<stem.endIndex, in: stem)
        return dngSuffixRegex.stringByReplacingMatches(in: stem, range: range, withTemplate: "")
    }

    /// 按原片 stem 匹配目录中的 DNG 或 HEIC（优先带 _DeepPrime 后缀的较新文件）
    public static func matchByStem(
        in directory: URL,
        extension ext: String,
        sources: [URL],
        preferSuffixed: Bool = true
    ) -> (matched: [URL], missing: [String]) {
        let fm = FileManager.default
        var index: [String: [(suffixed: Bool, url: URL, mtime: Date)]] = [:]
        if let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) {
            for url in entries where url.pathExtension.lowercased() == ext.lowercased() {
                guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                      vals.isRegularFile == true else { continue }
                let stem = url.deletingPathExtension().lastPathComponent
                let base = stripDenoiseSuffix(stem)
                let mtime = vals.contentModificationDate ?? .distantPast
                index[stem.lowercased(), default: []].append((false, url, mtime))
                if base.lowercased() != stem.lowercased() {
                    index[base.lowercased(), default: []].append((true, url, mtime))
                }
            }
        }
        var matched: [URL] = []
        var missing: [String] = []
        for src in sources {
            let key = src.deletingPathExtension().lastPathComponent.lowercased()
            if let choices = index[key], !choices.isEmpty {
                let best = choices.max { a, b in
                    if (a.suffixed == preferSuffixed) != (b.suffixed == preferSuffixed) {
                        return !(a.suffixed == preferSuffixed)
                    }
                    if a.mtime != b.mtime { return a.mtime < b.mtime }
                    return a.url.lastPathComponent.lowercased() < b.url.lastPathComponent.lowercased()
                }!
                matched.append(best.url)
            } else {
                missing.append(src.lastPathComponent)
            }
        }
        return (matched, missing)
    }
}
