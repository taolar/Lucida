import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
import Darwin

// This executable only addresses com.apple.Photos. It never uses AppleEvents,
// System Events, PhotoKit, system-wide AX elements, or permission-dialog clicks.
let helperVersion = "0.9.0"
let photosBundleID = "com.apple.Photos"

struct Failure: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct ReplayDetected: Error, LocalizedError {
    var errorDescription: String? { "此导入请求已启动过；禁止重放，已有结果保持不变" }
}

struct Request: Decodable {
    let mode: String
    let staging: String?
    let count: Int?
    let batchHeader: String?
    let resultPath: String
    let nonce: String
    let library: String?
    let progressPath: String?
    let verificationMode: String?
}

func safeHEICFilename(_ name: String) -> Bool {
    let allowed: Set<String> = ["heic", "heif", "hif", "jpg", "jpeg", "png", "mp4", "mov", "m4v"]
    return !name.isEmpty && !name.hasPrefix(".") && !name.contains("/")
        && !name.contains("\n") && !name.contains("\r") && !name.contains("\0")
        && allowed.contains(URL(fileURLWithPath: name).pathExtension.lowercased())
}

func confirmedCountProtocol(_ count: Int, header: String) throws -> String {
    guard count > 0, parseHeader(header)?.count == count else { throw Failure("本批实际张数与任务不符") }
    return "PHOTO_FINISH_IMPORTED_COUNT\t\(count)\t\(header)\t已核对本批\(count)张照片"
}

func acceptedNewBatchCount(_ actual: Int, total: Int, expectedNew: Int?) -> Bool {
    actual > 0 && actual <= total && (expectedNew == nil || expectedNew == actual)
}

func libraryValues(_ library: String) throws -> [String] {
    if library == "personal" { return ["你的图库", "个人图库", "Your Library", "Personal Library"] }
    if library == "shared" { return ["共享图库", "Shared Library"] }
    throw Failure("不支持的图库目标；请选择个人图库或共享图库")
}

func validatedProgressURL(_ path: String, staging: String?, jobsRoot: URL) throws -> URL {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let jobs = jobsRoot.standardizedFileURL
    let job = url.deletingLastPathComponent()
    guard path.hasPrefix("/"), !path.contains("\0"), !path.contains("\n"), !path.contains("\r"),
          url.lastPathComponent == "native-import-progress.json",
          let jobID = UUID(uuidString: job.lastPathComponent),
          jobID.uuidString.lowercased() == job.lastPathComponent,
          job.deletingLastPathComponent() == jobs,
          let staging, staging.hasPrefix("/") else { throw Failure("进度文件路径不属于本次任务") }
    let selection = job.appendingPathComponent("photos-selection")
    let permittedNames = ["photos-import", "PhotoFinish-" + job.lastPathComponent]
    let actualStage = URL(fileURLWithPath: staging).standardizedFileURL
    guard actualStage.deletingLastPathComponent().path == selection.path, permittedNames.contains(actualStage.lastPathComponent) else { throw Failure("进度文件与本次暂存目录不是同一任务") }
    // Check every component below the known jobs root, not just the output leaf.
    // This also rejects a job/selection/staging directory replaced with a link.
    for directory in [jobs, job, selection, actualStage] {
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw Failure("进度文件的任务目录必须是普通目录，不能是符号链接")
        }
    }
    let resolvedJobs = jobs.resolvingSymlinksInPath()
    guard job.resolvingSymlinksInPath().deletingLastPathComponent() == resolvedJobs,
          actualStage.resolvingSymlinksInPath() == resolvedJobs.appendingPathComponent(job.lastPathComponent)
            .appendingPathComponent("photos-selection").appendingPathComponent(actualStage.lastPathComponent).standardizedFileURL else {
        throw Failure("进度文件或暂存目录超出本次任务目录")
    }
    var info = stat()
    let status = url.path.withCString { Darwin.lstat($0, &info) }
    if status == 0 {
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw Failure("进度文件不是普通文件，拒绝覆盖") }
    } else if errno != ENOENT { throw Failure("无法核验进度文件类型") }
    return url
}

enum PhotosKey {
    case lastImportedItems, selectImportFiles
    var code: CGKeyCode {
        switch self { case .lastImportedItems: return 119; case .selectImportFiles: return 0 }
    }
    var flags: CGEventFlags {
        switch self { case .lastImportedItems: return []; case .selectImportFiles: return [.maskCommand] }
    }
}

func keyboardPair(_ key: PhotosKey) throws -> (CGEvent, CGEvent) {
    guard let source = CGEventSource(stateID: .combinedSessionState),
          let down = CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: true),
          let up = CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: false) else {
        throw Failure("不能生成照片界面按键")
    }
    down.flags = key.flags; up.flags = key.flags
    return (down, up)
}

// Photos exposes status and links on the same AX line, e.g. “正在同步 · 暂停”.
func cloudPhase(_ primary: String) -> String {
    let status = primary.components(separatedBy:"·")[0].trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
    if ["已暂停","同步暂停","已停止","paused","not syncing","无法同步","couldn’t sync","couldn't sync"].contains(where:status.contains) { return "paused" }
    let compact=status.replacingOccurrences(of:" ",with:"")
    if ["刚刚与icloud同步","已与icloud同步","已同步至icloud","已与icloud云端同步","syncedwithicloud","syncedtoicloud","justsynced","上次同步","lastsynced"].contains(where:compact.contains) { return "synced" }
    if ["已关闭icloud照片","icloud照片已关闭","icloudphotosisoff"].contains(where:compact.contains) { return "paused" }
    return "pending"
}

func supportedMode(_ mode: String) -> Bool { ["import", "verify-batch", "diagnose", "review-test", "close-preview", "cloud-status", "cloud-check"].contains(mode) }
func submitsImport(_ mode: String) -> Bool { mode == "import" }

struct ExpiredPanelReference: LocalizedError {
    let attribute: String
    var errorDescription: String? { "文件选择器刷新时 \(attribute) 的控件已失效，无法取得完整快照" }
}

// Only the read-only sheet snapshot is retried. Each new attempt starts at the
// Photos window, so controls collected before a refresh can never be returned.
func completePanelSnapshot<T>(deadline: Date, pause: () throws -> Void,
                              read: (_ first: Bool, _ until: Date) throws -> T) throws -> T {
    var until = min(deadline, Date().addingTimeInterval(12))
    var attempt = 0
    while true {
        do { return try read(attempt == 0, until) }
        catch let expired as ExpiredPanelReference {
            if attempt == 0 { until = min(deadline, Date().addingTimeInterval(2)) }
            guard attempt < 2, Date() < until else { throw expired }
            try pause()
            guard Date() < until else { throw expired }
            attempt += 1
        }
    }
}

// The file rows of NSOpenPanel aren't places to find panel buttons or path
// fields. In column view they can expose every ancestor folder, not just the
// staging parent. Keep the file-view root for subsequent scoped queries.
func filePanelControls<Node: Hashable>(_ root: Node, isFileView: (Node) throws -> Bool,
                                       children: (Node) throws -> [Node]) throws -> [Node] {
    var controls = [root], seen: Set<Node> = [root], index = 0
    while index < controls.count {
        let node = controls[index]; index += 1
        if try isFileView(node) { continue }
        for child in try children(node) where seen.insert(child).inserted {
            guard controls.count < 600 else { throw Failure("文件选择器外围控件超过检查上限；未提交") }
            controls.append(child)
        }
    }
    return controls
}

func attributeText(_ value: Any?) -> String {
    if let text = value as? String { return text }
    if let text = value as? NSAttributedString { return text.string }
    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
        return number.stringValue
    }
    return ""
}

func importsRowMatches(_ labels: [String], directTextLabels: [String]) -> Bool {
    (labels + directTextLabels).contains(where: { ["导入项目", "Imports"].contains($0) })
}

func scopedRowTextLabels<Node>(_ row: Node, children: (Node) -> [Node], role: (Node) -> String,
                               labels: (Node) -> [String]) -> [String] {
    let textRoles = [kAXStaticTextRole, kAXTextFieldRole]
    var result = [String]()
    for child in children(row) {
        if textRoles.contains(role(child)) { result += labels(child) }
        else if role(child) == kAXCellRole {
            result += labels(child)
            // Photos exposes sidebar titles as row -> AXCell -> text. Read
            // exactly those text children; never search unrelated descendants.
            for text in children(child) where textRoles.contains(role(text)) { result += labels(text) }
        }
    }
    return result
}

func uniqueImportsRow<Node>(_ rows: [Node], labels: (Node) -> [String], directTextLabels: (Node) -> [String],
                            visible: ((Node) -> Bool)? = nil) throws -> Node {
    let found = rows.filter { importsRowMatches(labels($0), directTextLabels: directTextLabels($0)) }
    guard !found.isEmpty else { throw Failure("未找到导入项目侧栏行（已检查\(rows.count)行的标签）") }
    if found.count > 1, let visible {
        let shown = found.filter(visible)
        guard shown.count == 1 else { throw Failure("导入项目侧栏行不唯一（匹配\(found.count)行，可见\(shown.count)行）") }
        return shown[0]
    }
    guard found.count == 1 else { throw Failure("导入项目侧栏行不唯一（匹配\(found.count)行）") }
    return found[0]
}

func scopedLibraryMenuChoice<Node>(_ target: Node, expectedValues: [String], children: (Node) -> [Node],
                                   role: (Node) -> String, labels: (Node) -> [String]) throws -> Node? {
    var pending: [(Node, Int)] = [(target, 0)], menus = [Node](), visited = 0
    while !pending.isEmpty {
        let (node, depth) = pending.removeFirst(); visited += 1
        guard visited <= 80 else { throw Failure("目标图库弹出菜单控件数量异常") }
        if role(node) == kAXMenuRole { menus.append(node); continue }
        if depth < 4 { pending.append(contentsOf: children(node).map { ($0, depth + 1) }) }
    }
    guard menus.count <= 1 else { throw Failure("目标图库自身的弹出菜单不唯一") }
    guard let menu = menus.first else { return nil }
    let choices = children(menu).filter {
        role($0) == kAXMenuItemRole && labels($0).contains(where: { expectedValues.contains($0) })
    }
    guard choices.count <= 1 else { throw Failure("目标图库弹出菜单中的所选项不唯一") }
    return choices.first
}

struct BatchHeader: Equatable {
    let text: String
    let date: Date
    let count: Int
}

struct PhotoRow {
    let timeKey: Int64
    let minutePrecision: Bool
    let sourceIndex: Int
    let x: Double
    let y: Double
}

func matches(_ text: String, _ pattern: String) -> [String]? {
    guard let re = try? NSRegularExpression(pattern: pattern),
          let match = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
    return (0..<match.numberOfRanges).map { i in
        guard let range = Range(match.range(at: i), in: text) else { return "" }
        return String(text[range])
    }
}

func parseHeader(_ text: String) -> BatchHeader? {
    guard let m = matches(text, "^导入于\\s*(\\d{4})年(\\d{1,2})月(\\d{1,2})日\\s*(\\d{1,2}):(\\d{2})\\s+([0-9,]+)个项目$"),
          let count = Int(m[6].replacingOccurrences(of: ",", with: "")), count > 0 else { return nil }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone.current
    let components = DateComponents(year: Int(m[1]), month: Int(m[2]), day: Int(m[3]), hour: Int(m[4]), minute: Int(m[5]))
    guard let date = cal.date(from: components), cal.component(.year, from: date) == components.year,
          cal.component(.month, from: date) == components.month, cal.component(.day, from: date) == components.day,
          cal.component(.hour, from: date) == components.hour, cal.component(.minute, from: date) == components.minute else { return nil }
    return BatchHeader(text: text, date: date, count: count)
}

// Photos' virtualized grid section can say "20 items" while the actual
// batch-navigation title says "159 items". A section title alone is never proof.
func scopedNavigationBatchHeader<Node>(_ elements: [Node], children: (Node) -> [Node], identifier: (Node) -> String,
                                      role: (Node) -> String, labels: (Node) -> [String]) throws -> BatchHeader? {
    let navigation = elements.filter { identifier($0) == "UXNavigationControllerSubtoolbar" }
    guard navigation.count <= 1 else { throw Failure("批次导航栏不唯一") }
    guard let parent = navigation.first else { return nil }
    var headers = [BatchHeader]()
    // Some Photos versions expose the complete batch title as the description
    // of a direct AXCell child, with date/count split into its text children.
    // Read only complete labels on this exact navigation container's immediate
    // children; never traverse grid cells or concatenate separated fragments.
    for node in children(parent) where [kAXStaticTextRole, "AXHeading", kAXCellRole].contains(role(node)) {
        for label in labels(node) {
            if let header = parseHeader(label), !headers.contains(header) { headers.append(header) }
        }
    }
    guard headers.count <= 1 else { throw Failure("完整批次导航标题不唯一") }
    return headers.first
}

func shouldLocateLatestBatch(previewGone: Bool, freshNavigation: Bool, hasProgress: Bool, alreadyLocated: Bool) -> Bool {
    previewGone && !freshNavigation && !hasProgress && !alreadyLocated
}

func completeSectionIndex(_ headers: [BatchHeader], navigation: BatchHeader?, count: Int,
                          inWindow: (BatchHeader) -> Bool) -> Int? {
    let matching = headers.indices.filter { inWindow(headers[$0]) }
    guard matching.count == 1, let i = matching.first, headers[i].count == count else { return nil }
    if let navigation, inWindow(navigation), navigation != headers[i] { return nil }
    return i
}

enum SectionVisibility { case incomplete, clippedBelow, complete }

func batchVisibility(viewport: CGRect, section: CGRect, heading: CGRect, assets: [CGRect], count: Int) -> SectionVisibility {
    // Photos lays out the section across the entire window, including the sidebar.
    // Only the actual heading and photos belong inside the grid horizontally.
    func insideGridWidth(_ rect: CGRect) -> Bool {
        !rect.isEmpty && rect.minX >= viewport.minX - 0.5 && rect.maxX <= viewport.maxX + 0.5
    }
    guard count > 0, assets.count == count, !section.isEmpty, !viewport.isEmpty, section.height <= viewport.height,
          section.minY > viewport.minY, insideGridWidth(heading), heading.minY >= section.minY,
          heading.maxY <= min(section.maxY, viewport.maxY), assets.allSatisfy({
              insideGridWidth($0) && $0.minY >= heading.maxY && $0.maxY <= section.maxY + 0.5
          }) else { return .incomplete }
    return section.maxY <= viewport.maxY ? .complete : .clippedBelow
}

enum VisibleBatchRead {
    case complete(BatchHeader, [AXUIElement], source: String)
    case clippedBelow(BatchHeader, grid: AXUIElement, knownContents: [AXUIElement], wheel: GridWheel)
}

func singleTileRow(viewport: CGRect, section: CGRect, heading: CGRect, assets: [CGRect], count: Int) -> Bool {
    guard count == 1, let tile = assets.first,
          batchVisibility(viewport: viewport, section: section, heading: heading, assets: assets, count: count) == .clippedBelow else { return false }
    // The entire usable width is exposed at the top of the only row. The native section
    // ends at this square tile, with no physical room for a second row or hidden column.
    return section.minX <= viewport.minX + 0.5 && abs(section.maxX - viewport.maxX) <= 0.5
        && abs(tile.minX - viewport.minX) <= 0.5 && tile.width >= 32 && abs(tile.width - tile.height) <= 1
        && viewport.maxY - tile.minY >= tile.height / 4 && tile.maxY > viewport.maxY
        && abs(section.maxY - tile.maxY) <= 0.5 && section.height < 2 * tile.height
}

func singleAssetMinute(_ file: URL) -> (minute: Int64, basis: String)? {
    guard let source = CGImageSourceCreateWithURL(file as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else { return nil }
    let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
    let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]
    if let stamp = (exif?[kCGImagePropertyExifDateTimeOriginal as String] ?? tiff?[kCGImagePropertyTIFFDateTime as String]) as? String {
        guard let parts = matches(stamp, "^(\\d{4}):(\\d{2}):(\\d{2}) (\\d{2}):(\\d{2}):\\d{2}$"),
              let minute = Int64(parts.dropFirst().joined()) else { return nil }
        return (minute, "embeddedDate")
    }
    // A synthetic HEIC may lack capture metadata. Only use its filesystem date if
    // both independent timestamps agree, and the actual Photos asset agrees too.
    guard let dates = try? file.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey]),
          let created = dates.creationDate, let modified = dates.contentModificationDate else { return nil }
    let format = DateFormatter()
    format.locale = Locale(identifier: "en_US_POSIX"); format.calendar = Calendar(identifier: .gregorian)
    format.timeZone = .current; format.dateFormat = "yyyyMMddHHmm"
    let minute = format.string(from: created)
    guard minute == format.string(from: modified), let key = Int64(minute) else { return nil }
    return (key, "matchingFileDates")
}

struct GridWheel {
    let point: CGPoint
    let pixels: Int32
}

func wheelToRevealSection(viewport: CGRect, section: CGRect, heading: CGRect, assets: [CGRect], count: Int) -> GridWheel? {
    guard batchVisibility(viewport: viewport, section: section, heading: heading, assets: assets, count: count) == .clippedBelow else { return nil }
    let hitArea = assets.lazy.map({ viewport.intersection($0) }).first(where: { $0.width >= 8 && $0.height >= 8 }) ?? viewport
    let overflow = ceil(section.maxY - viewport.maxY)
    let available = floor(section.minY - viewport.minY - 1)
    let distance = min(overflow + 16, available)
    guard distance >= overflow, distance > 0, distance <= 4096 else { return nil }
    return GridWheel(point: CGPoint(x: hitArea.midX, y: hitArea.midY), pixels: -Int32(distance))
}

func wheelCandidates(_ preferred: GridWheel, viewport: CGRect) -> [GridWheel] {
    // These are read-only hit-test probes. Only one verified point may receive an event.
    let interior = [(0.5, 0.5), (0.25, 0.35), (0.75, 0.35), (0.25, 0.65), (0.75, 0.65)]
    let points = [preferred.point] + interior.map { CGPoint(x: viewport.minX + viewport.width * $0.0, y: viewport.minY + viewport.height * $0.1) }
    return deduplicated(points.filter { viewport.contains($0) }, equal: ==).map { GridWheel(point: $0, pixels: preferred.pixels) }
}

struct WheelWindow: Equatable {
    let pid: pid_t
    let number: CGWindowID
}

func windowCovering(_ point: CGPoint, windows: [[String: Any]]) -> WheelWindow? {
    for window in windows {
        guard let alpha = window[kCGWindowAlpha as String] as? Double,
              let dictionary = window[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary) else { return nil }
        if alpha > 0, bounds.contains(point) {
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                  let number = window[kCGWindowNumber as String] as? CGWindowID, number > 0 else { return nil }
            return WheelWindow(pid: pid, number: number)
        }
    }
    return nil
}

func topWindow(at point: CGPoint) -> WheelWindow? {
    guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    return windowCovering(point, windows: windows)
}

func gridWheelEvent(_ wheel: GridWheel, window: WheelWindow) throws -> CGEvent {
    guard let source = CGEventSource(stateID: .combinedSessionState),
          let event = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1,
                              wheel1: wheel.pixels, wheel2: 0, wheel3: 0) else { throw Failure("无法创建照片网格滚轮事件") }
    event.flags = []; event.location = wheel.point
    event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(window.pid))
    return event
}

struct StableBatchReads<Asset: Equatable> {
    private var previous = "", priorAssets: [Asset] = [], reads = 0
    mutating func record(header: BatchHeader?, source: String, assets: [Asset]) -> Bool {
        guard let header else { reads = 0; return false }
        let signature = source + "|" + header.text
        reads = signature == previous && assets == priorAssets ? reads + 1 : 1
        previous = signature; priorAssets = assets
        return reads >= 3
    }
}

func nextMinute(after date: Date) -> Date {
    Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 60) * 60 + 60)
}

func failureText(_ message: String, submitted: Bool) -> String {
    (submitted ? "PHOTO_FINISH_SUBMITTED_UNVERIFIED：" : "PHOTO_FINISH_NOT_SUBMITTED：") + message
}

func freshHeader(_ header: BatchHeader, fence: Date, submitted: Date, now: Date, count: Int, before: Set<String>) -> Bool {
    guard header.count == count, !before.contains(header.text), header.date >= fence else { return false }
    let submitMinute = Date(timeIntervalSince1970: floor(submitted.timeIntervalSince1970 / 60) * 60)
    let nowMinute = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60)
    return header.date >= submitMinute && header.date <= nowMinute
}

func destinationLabelsAllowed(_ labels: [String], stagingName: String) -> Bool {
    guard !stagingName.isEmpty else { return false }
    let name = NSRegularExpression.escapedPattern(for: stagingName)
    if labels.contains(where: { matches($0, "(?i)^" + name + "\\s+(?:添加至|添加到|导入到|Add To|Import To)\\s*[:：]\\s*$") != nil }) { return true }
    return labels.contains(stagingName) && labels.contains(where: { matches($0, "(?i)^(?:添加至|添加到|导入到|Add To|Import To)\\s*[:：]\\s*$") != nil })
}

func sourceIndex(_ labels: [String], names: [String]) -> Int {
    var answer = 0
    for name in names {
        guard let m = matches(name, "^([0-9]{6})_.+\\.heic$"), let index = Int(m[1]), index > 0 else { continue }
        if labels.contains(where: { $0.contains(name) }) {
            if answer != 0 && answer != index { return 0 }
            answer = index
        }
    }
    return answer
}

func parsePhotoDate(_ text: String) -> (Int64, Bool)? {
    guard let m = matches(text, "^(\\d{4})年(\\d{1,2})月(\\d{1,2})日\\s*(\\d{1,2}):(\\d{2})(?::(\\d{2}))?(?:\\s|$|[,，])"),
          let y = Int(m[1]), let mon = Int(m[2]), let d = Int(m[3]), let h = Int(m[4]), let min = Int(m[5]) else { return nil }
    let sec = Int(m[6]) ?? 0
    guard y >= 1900, (1...12).contains(mon), (1...31).contains(d), h < 24, min < 60, sec < 60 else { return nil }
    let key = Int64(y) * 10_000_000_000 + Int64(mon) * 100_000_000 + Int64(d) * 1_000_000 + Int64(h) * 10_000 + Int64(min) * 100 + Int64(sec)
    return (key, m[6].isEmpty)
}

func verifyOrder(_ rows: [PhotoRow], count: Int) -> (Bool, String) {
    guard rows.count == count else { return (false, "仅能读取 \(rows.count)/\(count) 项日期，顺序待核验") }
    let positions = Set(rows.map { "\($0.x),\($0.y)" })
    guard positions.count == rows.count else { return (false, "项目位置重复，不能证明显示顺序") }
    let ordered = rows.sorted { a, b in a.y == b.y ? a.x < b.x : a.y < b.y }
    let minutes = rows.contains(where: { $0.minutePrecision })
    var prior: Int64 = -1, priorIndex = 0, priorKnown = 0, ties = 0
    for row in ordered {
        let key = minutes ? row.timeKey / 100 : row.timeKey
        if key < prior { return (false, "该批次界面日期出现倒序") }
        if row.sourceIndex > 0 {
            if row.sourceIndex > count || row.sourceIndex <= priorKnown { return (false, "界面文件序号与时间排序不一致") }
            priorKnown = row.sourceIndex
        }
        if key == prior {
            ties += 1
            if priorIndex <= 0 || row.sourceIndex <= priorIndex { return (false, "同时间项目序号不可读，连拍内部顺序待核验") }
        }
        prior = key; priorIndex = row.sourceIndex
    }
    return (true, "已验证\(count)项界面日期非递减（\(minutes ? "分钟" : "秒")精度），\(ties)组同时间项目由文件序号核对")
}

// Pure window-selection policy, shared by the AX adapter and self tests.
// Missing optional attributes are different from unreadable candidates.
struct MainWindowIdentity {
    let pid: pid_t?
    let role: String?
    let identifier: String?
    let unreadable: Bool
}

enum MainWindowSelection: Equatable {
    case empty, unreadable, ambiguous, selected(Int)
}

func lonePhotosInfoPanel(_ candidates: [MainWindowIdentity], pid: pid_t, sources: [[String: Any]],
                         malformed: Bool) -> Int? {
    guard !malformed, candidates.count == 2, sources.count == 4, pid > 0,
          candidates.allSatisfy({ $0.pid == pid && !$0.unreadable }) else { return nil }
    var seen = Set<String>()
    for source in sources {
        guard let attribute = source["attribute"] as? String, seen.insert(attribute).inserted,
              let state = source["state"] as? String else { return nil }
        switch attribute {
        case kAXWindowsAttribute: guard state == "value", source["count"] as? Int == 1 else { return nil }
        case kAXChildrenAttribute: guard state == "value", source["count"] as? Int == 2 else { return nil }
        case kAXMainWindowAttribute, kAXFocusedWindowAttribute:
            guard ["value", "no_value", "empty"].contains(state) else { return nil }
        default: return nil
        }
    }
    guard candidates.contains(where: { $0.role == kAXMenuBarRole }) else { return nil }
    return candidates.firstIndex { $0.role == kAXWindowRole && $0.identifier == "InfoPanel" }
}

func photosWindowMenuTarget(_ items: [(role: String, id: String, title: String)]) throws -> Int {
    let matches = items.indices.filter {
        items[$0].role == kAXMenuItemRole && items[$0].id == "makeKeyAndOrderFront:"
            && ["照片", "Photos"].contains(items[$0].title)
    }
    guard matches.count == 1 else { throw Failure("窗口菜单中没有唯一且身份可核验的“照片”窗口项；未选择窗口") }
    return matches[0]
}

func infoPanelHasNoDialog(_ childRoles: [String?], sheetCount: Int) -> Bool {
    guard sheetCount == 0 else { return false }
    return childRoles.allSatisfy { role in
        guard let role, !role.isEmpty else { return false }
        return ![kAXSheetRole, kAXWindowRole, kAXUnknownRole, "AXDialog", "AXPopover"].contains(role)
    }
}

func photosOpenConfiguration(hide: Bool = true) -> NSWorkspace.OpenConfiguration {
    let config = NSWorkspace.OpenConfiguration()
    config.activates = false
    config.hides = hide
    config.createsNewApplicationInstance = false
    config.allowsRunningApplicationSubstitution = false
    config.promptsUserIfNeeded = false
    return config
}

func mainWindowSelection(_ candidates: [MainWindowIdentity], photosPID: pid_t,
                         enumerationReadable: Bool, malformed: Bool) -> MainWindowSelection {
    guard photosPID > 0 else { return .unreadable }
    let matching = candidates.indices.filter {
        candidates[$0].pid == photosPID && candidates[$0].role == "AXWindow"
            && candidates[$0].identifier == "MainWindow" && !candidates[$0].unreadable
    }
    if matching.count > 1 { return .ambiguous }
    // A focused window alone cannot establish uniqueness when both complete
    // enumeration sources failed. Never guess through unreadable candidates.
    if !enumerationReadable || malformed || candidates.contains(where: {
        $0.pid == nil || ($0.pid == photosPID && $0.unreadable)
    }) { return .unreadable }
    return matching.first.map { .selected($0) } ?? .empty
}

func deduplicated<T>(_ values: [T], equal: (T, T) -> Bool) -> [T] {
    var answer: [T] = []
    for value in values where !answer.contains(where: { equal($0, value) }) { answer.append(value) }
    return answer
}

func axErrorName(_ error: AXError) -> String {
    switch error {
    case .success: return "success"
    case .failure: return "failure"
    case .illegalArgument: return "illegalArgument"
    case .invalidUIElement: return "invalidUIElement"
    case .cannotComplete: return "cannotComplete"
    case .attributeUnsupported: return "attributeUnsupported"
    case .noValue: return "noValue"
    case .notImplemented: return "notImplemented"
    case .apiDisabled: return "apiDisabled"
    default: return "AXError(\(error.rawValue))"
    }
}

func axReadState(_ error: AXError, hasValue: Bool) -> String {
    if error == .success { return hasValue ? "value" : "empty" }
    if error == .noValue { return "no_value" }
    if error == .attributeUnsupported { return "unsupported" }
    return "error"
}

struct AXAttributeRead {
    let value: CFTypeRef?
    let state: String
    let error: AXError?
    var optionalMissing: Bool { state == "empty" || state == "no_value" || state == "unsupported" }
}

final class AXPhotos {
    private(set) var app: NSRunningApplication!
    private(set) var root: AXUIElement!
    let deadline: Date
    var pid: pid_t { app.processIdentifier }
    let skipChrome: Set<String> = ["SidebarScrollView", "photos_collection_view", "IPXImportAssetsViewControllerAssetsView"]
    private var axErrorCount = 0
    private var axExpectedMissingCount = 0
    private var axFailureCount = 0
    private var recentAXErrors: [[String: Any]] = []
    private var recentAXFailures: [[String: Any]] = []
    private var windowProbe: [String: Any] = [:]
    private var windowProbeCount = 0
    private var lastFrontmostPID: pid_t = 0
    private var hideForImport = false
    private var usedForegroundSelection = false
    private var recoveryInfoPanel: AXUIElement?
    private var windowMenuRecovery = "not_attempted"
    private var sectionProbe: [String: Any] = [:]
    private var sectionScroll = "not_attempted"
    private var wheelProbe: [String: Any] = [:]
    var expectedSingleAssetMinute: (minute: Int64, basis: String)?

    func diagnosticPayload() -> [String: Any] {
        // Only stored values: emitting a failure receipt never issues AX/UI calls.
        ["photosPID": app?.processIdentifier ?? 0, "lastFrontmostPID": lastFrontmostPID,
         "windowProbeCount": windowProbeCount, "lastWindowProbe": windowProbe, "windowMenuRecovery": windowMenuRecovery,
         "foregroundSelection": usedForegroundSelection,
         "lastVisibleSectionProbe": sectionProbe, "sectionScroll": sectionScroll, "sectionWheel": wheelProbe,
         "axErrorCount": axErrorCount, "axExpectedMissingCount": axExpectedMissingCount,
         "axFailureCount": axFailureCount, "recentAXErrors": recentAXErrors,
         "recentAXFailures": recentAXFailures]
    }
    func storeWindowProbe(_ probe: [String: Any], sources: [[String: Any]]) {
        // A late poll with no AX time for any source carries no new evidence.
        if windowProbe.isEmpty || sources.contains(where: { $0["state"] as? String != "deadline" }) {
            windowProbe = probe
        }
    }
    func recordAXIssue(_ operation: String, attribute: String, state: String, error: AXError? = nil) {
        axErrorCount += 1
        var entry: [String: Any] = ["operation": String(operation.prefix(80)),
                                   "attribute": String(attribute.prefix(100)), "state": state]
        if let error { entry["code"] = error.rawValue; entry["error"] = axErrorName(error) }
        recentAXErrors.append(entry)
        if recentAXErrors.count > 16 { recentAXErrors.removeFirst(recentAXErrors.count - 16) }
        if error == .attributeUnsupported || error == .noValue {
            axExpectedMissingCount += 1
        } else {
            axFailureCount += 1
            recentAXFailures.append(entry)
            if recentAXFailures.count > 16 { recentAXFailures.removeFirst(recentAXFailures.count - 16) }
        }
    }

    init(deadline: Date) { self.deadline = deadline }
    func checkTime() throws { if Date() >= deadline { throw Failure("辅助程序已达到总时限，停止操作") } }
    func pause(_ seconds: TimeInterval = 0.2) throws { try checkTime(); Thread.sleep(forTimeInterval: seconds) }
    func wait<T>(_ seconds: TimeInterval, _ message: String, _ body: () throws -> T?) throws -> T {
        let until = min(Date().addingTimeInterval(seconds), deadline)
        repeat {
            try checkTime()
            if let value = try body() { return value }
            if Date() >= until { throw Failure(message) }
            try pause()
        } while true
    }
    func openPhotos() throws {
        let bundle = URL(fileURLWithPath: "/System/Applications/Photos.app", isDirectory: true)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: photosBundleID)
        // Never call app.hide() during 10-bit HEIC import: macOS 26B131 CoreAnimation crashes in
        // IIOIOSurfaceWrapper::copy_RGBA_10bit when hiding a window mid-10bit-thumbnail-commit.
        // Keep window unhidden in background (activates = false, hides = false).
        hideForImport = false
        guard running.count <= 1, running.allSatisfy({ $0.bundleURL?.standardizedFileURL == bundle.standardizedFileURL }) else {
            throw Failure("无法确定唯一的系统照片应用；未操作窗口")
        }
        if let existing = running.first {
            if existing.isHidden { existing.unhide() }
            app = existing
            root = AXUIElementCreateApplication(pid)
            if try mainWindowOrNil(until: Date().addingTimeInterval(2)) != nil { return }
        }
        // An activation alone leaves Photos windowless when its last library
        // window was closed. Opening the same application sends its reopen event.
        let sem = DispatchSemaphore(value: 0)
        var opened: NSRunningApplication?, openError: Error?
        NSWorkspace.shared.openApplication(at: bundle, configuration: photosOpenConfiguration(hide: running.first?.isActive != true)) { result, error in
            opened = result; openError = error; sem.signal()
        }
        guard sem.wait(timeout: .now() + max(0, min(15, deadline.timeIntervalSinceNow))) == .success else {
            throw Failure("打开照片超时；未操作窗口")
        }
        guard let opened, openError == nil else { throw Failure("无法打开照片：\(openError?.localizedDescription ?? "应用不可用")") }
        guard opened.bundleIdentifier == photosBundleID, opened.bundleURL?.standardizedFileURL == bundle.standardizedFileURL,
              running.first.map({ $0.processIdentifier == opened.processIdentifier }) ?? true else {
            throw Failure("照片应用身份或进程发生变化；未操作窗口")
        }
        app = opened
        root = AXUIElementCreateApplication(pid)
        if hideForImport && !app.isHidden { app.hide() }
        try checkTarget()
        let until = min(Date().addingTimeInterval(15), deadline)
        var samePanel: AXUIElement?, since = Date()
        while Date() < until {
            if try mainWindowOrNil(until: until) != nil { return }
            if let panel = recoveryInfoPanel, windowMenuRecovery == "not_attempted" {
                if let previous = samePanel, CFEqual(previous, panel) {
                    if Date().timeIntervalSince(since) >= 2 {
                        windowMenuRecovery = "checking_window_menu"
                        try showPhotosWindowFromMenu(panel, until: until)
                    }
                } else { samePanel = panel; since = Date() }
            } else { samePanel = nil }
            let remaining = until.timeIntervalSinceNow
            if remaining > 0 { try pause(min(0.2, remaining)) }
        }
        throw Failure(windowFailureDescription())
    }
    func checkTarget() throws {
        try checkTime()
        lastFrontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        guard app.bundleIdentifier == photosBundleID, !app.isTerminated else {
            throw Failure("照片进程已退出，请重新打开系统照片 App")
        }
    }
    func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
        readAttribute(node, name).value
    }
    func readAttribute(_ node: AXUIElement, _ name: String, until: Date? = nil) -> AXAttributeRead {
        let remaining = min(until ?? deadline, deadline).timeIntervalSinceNow
        guard remaining > 0 else {
            recordAXIssue("read", attribute: name, state: "deadline")
            return AXAttributeRead(value: nil, state: "deadline", error: nil)
        }
        let prepared = AXUIElementSetMessagingTimeout(node, Float(min(1.5, remaining)))
        guard prepared == .success else {
            recordAXIssue("prepare", attribute: name, state: "error", error: prepared)
            return AXAttributeRead(value: nil, state: "error", error: prepared)
        }
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(node, name as CFString, &value)
        let state = axReadState(error, hasValue: value != nil)
        if error != .success { recordAXIssue("read", attribute: name, state: state, error: error) }
        return AXAttributeRead(value: error == .success ? value : nil, state: state, error: error)
    }
    // AX message timeouts belong to each individual reference. They are not
    // inherited by child elements returned from the application reference.
    func prepare(_ node: AXUIElement) -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0 else { recordAXIssue("prepare", attribute: "", state: "deadline"); return false }
        let error = AXUIElementSetMessagingTimeout(node, Float(min(1.5, remaining)))
        if error != .success { recordAXIssue("prepare", attribute: "", state: "error", error: error) }
        return error == .success
    }
    func string(_ node: AXUIElement, _ name: String) -> String {
        attributeText(attribute(node, name))
    }
    func bool(_ node: AXUIElement, _ name: String) -> Bool { (attribute(node, name) as? NSNumber)?.boolValue ?? false }
    func nodes(_ node: AXUIElement, _ name: String = kAXChildrenAttribute) -> [AXUIElement] { attribute(node, name) as? [AXUIElement] ?? [] }
    func checkedNodes(_ node: AXUIElement, _ name: String, until: Date, allowMissing: Bool) throws -> [AXUIElement] {
        let read = readAttribute(node, name, until: until)
        if read.error == .invalidUIElement { throw ExpiredPanelReference(attribute: name) }
        if allowMissing && read.optionalMissing { return [] }
        guard let result = read.value as? [AXUIElement] else { throw Failure("文件面板属性 \(name) 读取不完整；未提交") }
        return result
    }
    func panelString(_ node: AXUIElement, _ name: String, until: Date, allowMissing: Bool = false) throws -> String? {
        let read = readAttribute(node, name, until: until)
        if read.error == .invalidUIElement { throw ExpiredPanelReference(attribute: name) }
        if allowMissing && read.optionalMissing { return nil }
        guard let value = read.value as? String else { throw Failure("文件面板属性 \(name) 读取不完整") }
        return value
    }
    func id(_ node: AXUIElement) -> String { string(node, "AXIdentifier") }
    func role(_ node: AXUIElement) -> String { string(node, kAXRoleAttribute) }
    func labels(_ node: AXUIElement) -> [String] { [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute, kAXHelpAttribute].map { string(node, $0) } }
    func windowFailureDescription() -> String {
        if windowProbe["state"] as? String == "empty" {
            return "照片窗口属性已读取，但没有唯一的 MainWindow 主窗口；未据此操作窗口"
        }
        let relevant = recentAXFailures.isEmpty ? recentAXErrors : recentAXFailures
        let errors = relevant.suffix(4).map { "\($0["attribute"] ?? ""):\($0["error"] ?? $0["state"] ?? "unknown")" }.joined(separator: ", ")
        return "照片主窗口读取失败（\(errors.isEmpty ? "候选不完整或属性类型不符" : errors)）；详见本次 AX 诊断，未据此操作窗口"
    }
    func mainWindowOrNil(until: Date? = nil, foreground: Bool = true) throws -> AXUIElement? {
        recoveryInfoPanel = nil
        if foreground { try checkTarget() }
        let probeDeadline = min(Date().addingTimeInterval(5), min(until ?? deadline, deadline))
        guard Date() < probeDeadline else { return nil }
        windowProbeCount += 1
        var queries: [[String: Any]] = [], rawCandidates: [AXUIElement] = []
        var enumerationReadable = false, malformed = false
        // Single-element and array attributes are deliberately decoded separately.
        for (name, isArray) in [(kAXWindowsAttribute, true), (kAXMainWindowAttribute, false),
                                (kAXFocusedWindowAttribute, false), (kAXChildrenAttribute, true)] {
            if foreground { try checkTarget() }
            let read = readAttribute(root, name, until: probeDeadline)
            var query: [String: Any] = ["attribute": name, "state": read.state]
            if let error = read.error, error != .success { query["code"] = error.rawValue; query["error"] = axErrorName(error) }
            if let value = read.value {
                if isArray, CFGetTypeID(value) == CFArrayGetTypeID(), let array = value as? [AnyObject] {
                    if array.count > 32 {
                        query["state"] = "too_many_candidates"; malformed = true
                        recordAXIssue("decode", attribute: name, state: "too_many_candidates")
                    } else {
                        var valid = true
                        for element in array {
                            guard CFGetTypeID(element) == AXUIElementGetTypeID() else { valid = false; continue }
                            rawCandidates.append(unsafeBitCast(element, to: AXUIElement.self))
                        }
                        query["count"] = array.count
                        if valid { enumerationReadable = true }
                        else {
                            query["state"] = "invalid_element_type"; malformed = true
                            recordAXIssue("decode", attribute: name, state: "invalid_element_type")
                        }
                    }
                } else if !isArray, CFGetTypeID(value) == AXUIElementGetTypeID() {
                    rawCandidates.append(unsafeBitCast(value, to: AXUIElement.self)); query["count"] = 1
                } else {
                    query["state"] = "invalid_type"; malformed = true
                    recordAXIssue("decode", attribute: name, state: "invalid_type")
                }
            }
            queries.append(query)
        }
        let candidates = deduplicated(rawCandidates, equal: { CFEqual($0, $1) })
        var identities: [MainWindowIdentity] = [], rows: [[String: Any]] = []
        for node in candidates {
            if foreground { try checkTarget() }
            guard Date() < probeDeadline else {
                malformed = true; recordAXIssue("identify", attribute: "window", state: "deadline"); break
            }
            var owner: pid_t = 0
            let ownerError = AXUIElementGetPid(node, &owner)
            var row: [String: Any] = ["pid": owner, "pidRead": axErrorName(ownerError)]
            guard ownerError == .success else {
                recordAXIssue("pid", attribute: "window", state: "error", error: ownerError)
                identities.append(MainWindowIdentity(pid: nil, role: nil, identifier: nil, unreadable: true)); rows.append(row); continue
            }
            guard owner == pid else {
                identities.append(MainWindowIdentity(pid: owner, role: nil, identifier: nil, unreadable: false)); rows.append(row); continue
            }
            let roleRead = readAttribute(node, kAXRoleAttribute, until: probeDeadline)
            let candidateRole = roleRead.value as? String
            var identifier: String?, unreadable = candidateRole == nil
            row["roleState"] = roleRead.state
            if let candidateRole { row["role"] = String(candidateRole.prefix(100)) }
            if candidateRole == kAXWindowRole {
                let idRead = readAttribute(node, "AXIdentifier", until: probeDeadline)
                identifier = idRead.value as? String
                unreadable = identifier == nil && !idRead.optionalMissing
                row["identifierState"] = idRead.state
                if let identifier { row["identifier"] = String(identifier.prefix(100)) }
                if idRead.value != nil && identifier == nil { recordAXIssue("decode", attribute: "AXIdentifier", state: "invalid_type") }
            }
            if roleRead.value != nil && candidateRole == nil { recordAXIssue("decode", attribute: kAXRoleAttribute, state: "invalid_type") }
            identities.append(MainWindowIdentity(pid: owner, role: candidateRole, identifier: identifier, unreadable: unreadable)); rows.append(row)
        }
        let selection = mainWindowSelection(identities, photosPID: pid, enumerationReadable: enumerationReadable, malformed: malformed)
        let latestProbe: [String: Any] = ["state": String(describing: selection), "sources": queries,
                       "enumerationReadable": enumerationReadable, "malformed": malformed,
                       "candidateCount": candidates.count, "inspectedCandidateCount": identities.count,
                       "uninspectedCandidateCount": max(0, candidates.count - identities.count),
                       "candidates": Array(rows.prefix(12)), "omittedCandidates": max(0, rows.count - 12)]
        storeWindowProbe(latestProbe, sources: queries)
        if until != nil, selection == .empty,
           let index = lonePhotosInfoPanel(identities, pid: pid, sources: queries, malformed: malformed) {
            let panel = candidates[index]
            let sheets = try checkedNodes(panel, "AXSheets", until: probeDeadline, allowMissing: true)
            let children = try checkedNodes(panel, kAXChildrenAttribute, until: probeDeadline, allowMissing: false)
            if children.count <= 64,
               infoPanelHasNoDialog(children.map { readAttribute($0, kAXRoleAttribute, until: probeDeadline).value as? String },
                                    sheetCount: sheets.count) { recoveryInfoPanel = panel }
        }
        if foreground { try checkTarget() }
        switch selection {
        case .ambiguous: throw Failure("照片主窗口不唯一；拒绝选择任意窗口")
        case .selected(let index): return candidates[index]
        case .empty, .unreadable: return nil
        }
    }
    func showPhotosWindowFromMenu(_ panel: AXUIElement, until: Date) throws {
        try checkTarget()
        func text(_ node: AXUIElement, _ key: String) throws -> String {
            let read = readAttribute(node, key, until: until)
            if read.optionalMissing && key != kAXRoleAttribute { return "" }
            guard let value = read.value as? String else { throw Failure("窗口菜单属性不可读；未选择窗口") }
            return value
        }
        func children(_ node: AXUIElement) throws -> [AXUIElement] {
            let children = try checkedNodes(node, kAXChildrenAttribute, until: until, allowMissing: false)
            guard children.count <= 100 else { throw Failure("窗口菜单范围不清楚；未选择窗口") }
            return children
        }
        guard let value = readAttribute(root, kAXMenuBarAttribute, until: until).value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { throw Failure("无法核对照片菜单栏") }
        let bar = unsafeBitCast(value, to: AXUIElement.self)
        guard try text(bar, kAXRoleAttribute) == kAXMenuBarRole else { throw Failure("照片菜单栏类型异常") }
        let windows = try children(bar).filter { node in
            try text(node, kAXRoleAttribute) == kAXMenuBarItemRole && ["窗口", "Window"].contains(text(node, kAXTitleAttribute))
        }
        guard windows.count == 1 else { throw Failure("照片的窗口菜单不唯一") }
        try press(windows[0])
        let menus = try children(windows[0]).filter { try text($0, kAXRoleAttribute) == kAXMenuRole }
        guard menus.count == 1 else { throw Failure("窗口菜单内容不唯一；未选择窗口") }
        let entries = try children(menus[0])
        let index = try photosWindowMenuTarget(entries.map { node in
            (try text(node, kAXRoleAttribute), try text(node, "AXIdentifier"), try text(node, kAXTitleAttribute))
        })
        if try mainWindowOrNil(until: until) != nil { return }
        guard let current = recoveryInfoPanel, CFEqual(current, panel),
              (readAttribute(entries[index], kAXEnabledAttribute, until: until).value as? NSNumber)?.boolValue == true,
              Date() < until else {
            throw Failure("照片窗口或菜单状态变化；未选择窗口")
        }
        try press(entries[index])
        windowMenuRecovery = "pressed_photos_window_once"
    }
    func mainWindow() throws -> AXUIElement { guard let main = try mainWindowOrNil() else { throw Failure(windowFailureDescription()) }; return main }
    func sheets(_ main: AXUIElement) -> [AXUIElement] {
        var found = nodes(main, "AXSheets")
        for node in nodes(main).filter({ role($0) == kAXSheetRole }) {
            if !found.contains(where: { CFEqual($0, node) }) { found.append(node) }
        }
        return found
    }
    func descendants(_ root: AXUIElement, limit: Int = 800, depth: Int = 20, chrome: Bool = false) throws -> [AXUIElement] {
        var pending: [(AXUIElement, Int)] = [(root, 0)], answer: [AXUIElement] = [], seen = Set<CFHashCode>()
        let until = min(Date().addingTimeInterval(12), deadline)
        while !pending.isEmpty {
            try checkTime()
            if Date() > until { throw Failure("读取照片控件超过12秒") }
            let (node, level) = pending.removeFirst()
            let hash = CFHash(node); if seen.contains(hash) { continue }; seen.insert(hash)
            answer.append(node)
            if answer.count > limit { throw Failure("照片控件数量超过检查上限") }
            if level >= depth { continue }
            let identifier = id(node)
            if chrome && (skipChrome.contains(identifier) || identifier.hasPrefix("mediaKind_asset")) { continue }
            pending.append(contentsOf: nodes(node).map { ($0, level + 1) })
        }
        return answer
    }
    func snapshot() throws -> [AXUIElement] {
        let main = try mainWindow(), sheets = sheets(main)
        if sheets.count > 1 { throw Failure("照片同时有多个对话框") }
        guard let firstSheet = sheets.first else { return try descendants(main, chrome: true) }
        return try completePanelSnapshot(deadline: deadline, pause: { try self.pause(0.12) }) { first, until in
            let sheet: AXUIElement
            if first { sheet = firstSheet }
            else {
                guard let fresh = try self.mainWindowOrNil(until: until) else { throw Failure(self.windowFailureDescription()) }
                var current = try self.checkedNodes(fresh, "AXSheets", until: until, allowMissing: true)
                for node in try self.checkedNodes(fresh, kAXChildrenAttribute, until: until, allowMissing: false) {
                    if try self.panelString(node, kAXRoleAttribute, until: until) == kAXSheetRole,
                       !current.contains(where: { CFEqual($0, node) }) { current.append(node) }
                }
                guard current.count == 1 else { throw Failure("文件选择器刷新后无法确认唯一对话框") }
                sheet = current[0]
            }
            guard try self.panelString(sheet, "AXIdentifier", until: until, allowMissing: true) == "open-panel" else {
                if !first { throw Failure("文件选择器刷新后已切换到其他对话框") }
                return try self.descendants(sheet, limit: 600)
            }
            return try filePanelControls(sheet, isFileView: { node in
                let id = try self.panelString(node, "AXIdentifier", until: until, allowMissing: true)
                guard id == "ColumnView" || id == "ListView" else { return false }
                let role = try self.panelString(node, kAXRoleAttribute, until: until)
                return id == "ColumnView" ? role == kAXBrowserRole : (role == kAXOutlineRole || role == kAXTableRole)
            }, children: { try self.checkedNodes($0, kAXChildrenAttribute, until: until, allowMissing: true) })
        }
    }
    func uniqueID(_ identifier: String, in list: [AXUIElement]) throws -> AXUIElement? {
        let found = list.filter { id($0) == identifier }
        if found.count > 1 { throw Failure("控件 \(identifier) 不唯一") }
        return found.first
    }
    func waitID(_ identifier: String, seconds: TimeInterval = 10) throws -> AXUIElement {
        try wait(seconds, "等待控件 \(identifier) 超时") { try self.uniqueID(identifier, in: self.snapshot()) }
    }
    func actionNames(_ node: AXUIElement) -> [String] {
        guard prepare(node) else { return [] }
        var actions: CFArray?
        guard AXUIElementCopyActionNames(node, &actions) == .success else { return [] }
        return actions as? [String] ?? []
    }
    func press(_ node: AXUIElement) throws {
        try checkTarget()
        guard actionNames(node).contains(kAXPressAction) else { throw Failure("目标控件未提供 AXPress") }
        try checkTarget()
        guard prepare(node) else { throw Failure("点击前已达到AX时限或无法设置消息时限") }
        let result = AXUIElementPerformAction(node, kAXPressAction as CFString)
        guard result == .success else { throw Failure("点击控件失败：\(result.rawValue)") }
    }
    func set(_ node: AXUIElement, _ name: String, _ value: CFTypeRef) throws {
        try checkTarget()
        guard try isSettable(node, name) else { throw Failure("控件属性 \(name) 不允许修改") }
        try checkTarget()
        guard prepare(node) else { throw Failure("设置前已达到AX时限或无法设置消息时限") }
        let result = AXUIElementSetAttributeValue(node, name as CFString, value)
        guard result == .success else { throw Failure("设置控件失败：\(result.rawValue)") }
    }
    func isSettable(_ node: AXUIElement, _ name: String) throws -> Bool {
        try checkTime()
        guard prepare(node) else { throw Failure("读取属性可写状态前无法设置AX时限") }
        var value = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(node, name as CFString, &value) == .success && value.boolValue
    }
    func key(_ key: PhotosKey) throws {
        try checkTarget()
        guard CGPreflightPostEventAccess() else { throw Failure("辅助程序缺少发送按键权限；未请求弹窗") }
        let elements = try snapshot()
        switch key {
        case .selectImportFiles:
            guard let grid=try uniqueID("IPXImportAssetsViewControllerAssetsView",in:elements),
                  try uniqueID("importSelectedAction:",in:elements) != nil, sheets(try mainWindow()).isEmpty else {
                throw Failure("当前不是照片导入预览，已停止选择")
            }
            if !bool(grid,kAXFocusedAttribute), try isSettable(grid,kAXFocusedAttribute) {
                try set(grid,kAXFocusedAttribute,kCFBooleanTrue)
            }
            guard bool(grid,kAXFocusedAttribute) else { throw Failure("本批预览未获得焦点") }
        case .lastImportedItems:
            guard try uniqueID("importAllItemsAction:", in: elements) == nil,
                  let collection = try uniqueID("photos_collection_view", in: elements), bool(collection, kAXFocusedAttribute) else {
                throw Failure("导入项目网格未取得焦点，拒绝发送定位按键")
            }
        }
        let (down, up) = try keyboardPair(key)
        try checkTarget()
        // Scope both halves to Photos even if the user switches apps between them.
        down.postToPid(pid); up.postToPid(pid)
        try checkTarget()
    }
    func ensureNoSheet() throws { if !sheets(try mainWindow()).isEmpty { throw Failure("照片已有对话框；未开始导入") } }
    func sidebarContext() throws -> (scroll: AXUIElement, outline: AXUIElement, rows: [AXUIElement]) {
        let main = try mainWindow()
        let all = try descendants(main, chrome: true)
        guard let sidebarRoot = try uniqueID("SidebarScrollView", in: all),
              let sidebar = try uniqueID("SidebarOutlineView", in: descendants(sidebarRoot, limit: 500, depth: 5)) else { throw Failure("找不到导入项目侧栏") }
        var rows = nodes(sidebar, kAXRowsAttribute).filter { role($0) == kAXRowRole }
        for row in nodes(sidebar).filter({ role($0) == kAXRowRole }) {
            if !rows.contains(where: { CFEqual($0, row) }) { rows.append(row) }
        }
        return (sidebarRoot, sidebar, rows)
    }
    func sidebarRows() throws -> [AXUIElement] { try sidebarContext().rows }
    func frame(_ node: AXUIElement) -> CGRect? {
        guard let position = attribute(node, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(node, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite,
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
    func directRowTextLabels(_ row: AXUIElement) -> [String] {
        scopedRowTextLabels(row, children: { self.nodes($0) }, role: { self.role($0) }, labels: { self.labels($0) })
    }
    func sidebarDiagnostic() throws -> [String: Any] {
        let rows = try sidebarRows()
        var entries = [[String: Any]](), labelledCount = 0, matchCount = 0
        func compact(_ values: [String]) -> [String] { Array(Set(values.filter { !$0.isEmpty }.map { String($0.prefix(256)) })).sorted() }
        for (index, row) in rows.enumerated() {
            let own = compact(labels(row)), text = compact(directRowTextLabels(row))
            guard !own.isEmpty || !text.isEmpty else { continue }
            labelledCount += 1
            let candidate = importsRowMatches(own, directTextLabels: text)
            if candidate { matchCount += 1 }
            // Keep every exact candidate plus a bounded labelled sample. Empty
            // rows/attributes previously inflated receipts beyond 64 KiB.
            guard entries.count < 48 || candidate else { continue }
            entries.append(["index": index, "role": role(row), "id": id(row),
                            "labels": own, "textLabels": text, "importsCandidate": candidate])
        }
        return ["rowCount": rows.count, "labelledRowCount": labelledCount, "importsCandidateCount": matchCount,
                "omittedLabelledRows": labelledCount - entries.count, "rows": entries]
    }
    func libraryFooter(_ main: AXUIElement) throws -> (AXUIElement, AXUIElement?)? {
        // Grid thumbnails can number in the thousands. Read the footer first.
        var stack = [main], visited = Set<CFHashCode>()
        var subtitle: AXUIElement?, detail: AXUIElement?
        while let node = stack.popLast() {
            try checkTime()
            if !visited.insert(CFHash(node)).inserted { continue }
            let identifier = id(node)
            if identifier == "FooterSubtitle" { subtitle = node }
            if identifier == "FooterSubSubtitle" { detail = node }
            if let subtitle, let detail { return (subtitle, detail) }
            if identifier.hasPrefix("mediaKind_asset") || ["SidebarScrollView","photos_collection_view"].contains(identifier) { continue }
            if visited.count > 1200 { break }
            stack.append(contentsOf: nodes(node))
        }
        return subtitle.map { ($0,detail) }
    }
    func cloudStatus(showLibrary: Bool) throws -> [String:Any] {
        let main: AXUIElement
        if showLibrary {
            main = try mainWindow()
            if !sheets(main).isEmpty { throw Failure("照片已有提示框，同步状态待确认") }
            if try libraryFooter(main) == nil {
                let rows = try sidebarRows().filter { row in
                    (self.labels(row) + self.directRowTextLabels(row)).contains { ["图库","Library"].contains($0) }
                }
                guard rows.count == 1 else { throw Failure("无法定位「图库」侧栏") }
                if actionNames(rows[0]).contains(kAXPressAction) { try press(rows[0]) }
                else { try set(rows[0], kAXSelectedAttribute, kCFBooleanTrue) }
            }
        } else {
            guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: photosBundleID).first else {
                throw Failure("照片已关闭，同步状态待确认")
            }
            app = running; root = AXUIElementCreateApplication(pid)
            main = try wait(6,"无法读取照片图库窗口，同步状态待确认") {
                try self.mainWindowOrNil(until:Date().addingTimeInterval(1),foreground:false)
            }
        }
        let footer = try wait(showLibrary ? 8 : 2, "照片未显示 iCloud 图库状态") {
            try self.libraryFooter(main)
        }
        let primary = string(footer.0,kAXValueAttribute)
        let secondary = footer.1.map { string($0,kAXValueAttribute) } ?? ""
        let text = [primary,secondary].filter { !$0.isEmpty }.joined(separator:" · ")
        return ["cloudState":cloudPhase(primary), "systemStatus":text]
    }
    func confirmScopedSheet(textMatches:[String], buttons:[String], allTitles:[String] = []) throws {
        let end = Date().addingTimeInterval(2)
        while Date() < end {
            let dialogs = sheets(try mainWindow())
            if dialogs.isEmpty { try pause(0.15); continue }
            guard dialogs.count == 1 else { throw Failure("照片同时打开多个提示框") }
            let elements = try descendants(dialogs[0],limit:100)
            let body = elements.filter { [kAXStaticTextRole,kAXTextFieldRole].contains(role($0)) }.flatMap(labels).joined(separator:" ").lowercased()
            guard textMatches.contains(where:body.contains) else { throw Failure("照片显示了需要核对的提示框") }
            let choices = elements.filter { role($0)==kAXButtonRole && bool($0,kAXEnabledAttribute) && !Set(labels($0)).isDisjoint(with:buttons) }
            guard choices.count == 1 else { throw Failure("照片提示框中的操作无法确认") }
            if !allTitles.isEmpty, let toggle = elements.first(where:{ role($0)==kAXCheckBoxRole && !Set(labels($0)).isDisjoint(with:allTitles) }),
               !bool(toggle,kAXValueAttribute) { try press(toggle) }
            try press(choices[0])
            return
        }
    }
    func selectAllInPreview() throws {
        let elements = try snapshot()
        guard let grid = try uniqueID("IPXImportAssetsViewControllerAssetsView", in: elements),
              try uniqueID("importSelectedAction:", in: elements) != nil, sheets(try mainWindow()).isEmpty,
              let menuBar = attribute(root,kAXMenuBarAttribute), CFGetTypeID(menuBar) == AXUIElementGetTypeID()
        else { throw Failure("未找到本批照片预览，无法选择") }
        if !bool(grid,kAXFocusedAttribute), try isSettable(grid,kAXFocusedAttribute) {
            try set(grid,kAXFocusedAttribute,kCFBooleanTrue)
        }
        let bar = unsafeBitCast(menuBar,to:AXUIElement.self)
        let edit = nodes(bar).filter { ["编辑","Edit"].contains(string($0,kAXTitleAttribute)) }
        guard edit.count == 1 else { throw Failure("照片的编辑菜单不可用") }
        let choices = try descendants(edit[0],limit:180,depth:3).filter {
            role($0) == kAXMenuItemRole && ["全选","Select All"].contains(string($0,kAXTitleAttribute))
        }
        guard choices.count == 1 else { throw Failure("照片预览的全选命令不唯一（\(choices.count)）") }
        // A background menu can retain an old enabled flag until the menu is validated.
        // This command only selects the current preview. Verify the actual import button below.
        try press(choices[0])
    }
    func batchImportButton(stagingName: String, library: String) throws -> AXUIElement {
        try destination(stagingName:stagingName,library:library,allowChange:false)
        func enabledButton(_ identifier: String) throws -> AXUIElement? {
            let elements = try snapshot()
            guard let button = try uniqueID(identifier, in: elements), bool(button,kAXEnabledAttribute) else { return nil }
            return button
        }
        if !app.isActive {
            try selectAllInPreview()
            let until = Date().addingTimeInterval(0.8)
            repeat {
                if let button = try enabledButton("importSelectedAction:") { return button }
                try pause(0.1)
            } while Date()<until
            usedForegroundSelection = true
            app.unhide()
            if let bundle = app.bundleURL {
                let actSem = DispatchSemaphore(value: 0)
                let cfg = NSWorkspace.OpenConfiguration()
                cfg.activates = true
                cfg.createsNewApplicationInstance = false
                NSWorkspace.shared.openApplication(at: bundle, configuration: cfg) { _, _ in actSem.signal() }
                _ = actSem.wait(timeout: .now() + 5)
            } else {
                _ = app.activate()
            }
            let _: Bool = try wait(5,"照片预览未取得前台") {
                self.app.isActive && !self.app.isHidden && NSWorkspace.shared.frontmostApplication?.processIdentifier == self.pid ? true : nil
            }
        }
        try destination(stagingName:stagingName,library:library,allowChange:false)
        try key(.selectImportFiles)
        // Photos exposes Import All when the whole preview is already selected.
        let selectionDeadline = Date().addingTimeInterval(0.6)
        return try wait(6,"照片没有启用本批导入按钮") {
            if let selected = try enabledButton("importSelectedAction:") { return selected }
            if Date() < selectionDeadline { return nil }
            return try enabledButton("importAllItemsAction:")
        }
    }
    func finishPresentation() {
        if hideForImport, let app, app.isActive { app.hide() }
    }
    func ensureImportsPage() throws {
        let main = try mainWindow()
        if ["导入项目", "Imports"].contains(string(main, kAXTitleAttribute)) { return }
        let sidebar = try sidebarContext()
        let candidates = sidebar.rows.filter { importsRowMatches(labels($0), directTextLabels: directRowTextLabels($0)) }
        let visibleRows = nodes(sidebar.outline, kAXVisibleRowsAttribute)
        let visibleCandidates = candidates.filter { row in visibleRows.contains(where: { CFEqual($0, row) }) }
        let viewport = frame(sidebar.scroll)
        let row = try uniqueImportsRow(candidates, labels: { self.labels($0) }, directTextLabels: { self.directRowTextLabels($0) }, visible: { row in
            if visibleCandidates.count == 1 { return CFEqual(visibleCandidates[0], row) }
            guard let viewport, let bounds = self.frame(row) else { return false }
            return viewport.intersects(bounds)
        })
        if actionNames(row).contains(kAXPressAction) { try press(row) }
        else { try set(row, kAXSelectedAttribute, kCFBooleanTrue) }
        let _: Bool = try wait(5, "没有切换到导入项目") {
            let current = try self.mainWindow()
            let collection = try self.uniqueID("photos_collection_view", in: self.snapshot())
            return ["导入项目", "Imports"].contains(self.string(current, kAXTitleAttribute)) && self.bool(row, kAXSelectedAttribute)
                && collection != nil ? true : nil
        }
    }
    func sectionHeaders() throws -> [(BatchHeader, AXUIElement)] {
        guard let collection = try uniqueID("photos_collection_view", in: snapshot()) else { return [] }
        var answer: [(BatchHeader, AXUIElement)] = []
        let sections = nodes(collection)
        if sections.count > 1000 { throw Failure("批次节数量超过检查上限") }
        for section in sections {
            try checkTime()
            // The native section header is in its first children. Never read
            // thousands of asset roles merely to find the section's button.
            let buttons = nodes(section).prefix(8).filter { role($0) == kAXButtonRole }
            var headers = [BatchHeader]()
            for button in buttons {
                for label in labels(button) { if let header = parseHeader(label), !headers.contains(header) { headers.append(header) } }
            }
            if headers.count > 1 { throw Failure("单个批次节内出现多个标题") }
            if let header = headers.first { answer.append((header, section)) }
        }
        return answer
    }
    func navigationBatchHeader(in elements: [AXUIElement]) throws -> BatchHeader? {
        try scopedNavigationBatchHeader(elements, children: { self.nodes($0) }, identifier: { self.id($0) },
                                        role: { self.role($0) }, labels: { self.labels($0) })
    }
    // Section headings can report the size of the visible slice. Accept this
    // alternative only when the entire native section and every item fit in the grid.
    func completeVisibleBatch(in elements: [AXUIElement], navigation: BatchHeader?, count: Int, library: String,
                              inWindow: (BatchHeader) -> Bool) throws -> VisibleBatchRead? {
        sectionProbe = ["stage": "imports_grid_and_library"]
        guard let main = elements.first, id(main) == "MainWindow", ["导入项目", "Imports"].contains(string(main, kAXTitleAttribute)),
              let filter = try uniqueID("IPXToolbarItemIDSwitchLibrary", in: elements), role(filter) == kAXPopUpButtonRole,
              try libraryValues(library).contains(string(filter, kAXValueAttribute)),
              let grid = try uniqueID("GridScrollView", in: elements), let viewport = frame(grid),
              let collection = try uniqueID("photos_collection_view", in: elements),
              nodes(grid).contains(where: { CFEqual($0, collection) }),
              let groups = attribute(collection, kAXChildrenAttribute) as? [AXUIElement], !groups.isEmpty, groups.count <= 1000 else { return nil }
        sectionProbe = ["stage": "section_headings", "sectionCount": groups.count]
        var headers: [BatchHeader] = [], children: [[AXUIElement]] = []
        for group in groups {
            try checkTarget()
            guard let items = attribute(group, kAXChildrenAttribute) as? [AXUIElement], let heading = items.first,
                  role(heading) == kAXButtonRole,
                  let header = parseHeader(string(heading, kAXDescriptionAttribute)) else { return nil }
            headers.append(header); children.append(items)
        }
        sectionProbe["stage"] = "matching_complete_section"
        guard let index = completeSectionIndex(headers, navigation: navigation, count: count, inWindow: inWindow) else { return nil }
        sectionProbe = ["stage": "section_and_heading_bounds", "header": headers[index].text]
        guard let bounds = frame(groups[index]), let heading = children[index].first,
              id(heading).hasPrefix("mediaKind_asset"), let headingFrame = frame(heading) else { return nil }
        let assets = Array(children[index].dropFirst())
        sectionProbe = ["stage": "asset_count_and_identity", "header": headers[index].text, "assetCount": assets.count,
                        "viewport": NSStringFromRect(viewport), "section": NSStringFromRect(bounds), "heading": NSStringFromRect(headingFrame)]
        guard assets.count == count else { return nil }
        // All assets may legitimately share the literal "mediaKind_asset" ID.
        // Native AX references, not that label, must be distinct.
        var seen = Set<AXUIElement>(), frames: [CGRect] = []
        for asset in assets {
            try checkTarget()
            let r = role(asset)
            guard !r.isEmpty, r != kAXUnknownRole, r != kAXButtonRole, id(asset).hasPrefix("mediaKind_asset"),
                  seen.insert(asset).inserted, let bounds = frame(asset) else { return nil }
            frames.append(bounds)
        }
        sectionProbe["stage"] = "fully_visible_bounds"
        sectionProbe["assetBounds"] = frames.prefix(3).map(NSStringFromRect)
        switch batchVisibility(viewport: viewport, section: bounds, heading: headingFrame, assets: frames, count: count) {
        case .incomplete: return nil
        case .clippedBelow:
            sectionProbe["stage"] = "clipped_below"
            if singleTileRow(viewport: viewport, section: bounds, heading: headingFrame, assets: frames, count: count),
               let expected = expectedSingleAssetMinute,
               let observed = parsePhotoDate(string(assets[0], kAXDescriptionAttribute)), observed.0 / 100 == expected.minute {
                sectionProbe["stage"] = "complete_single_row"
                sectionProbe["captureMinute"] = expected.minute; sectionProbe["timeSource"] = expected.basis
                return .complete(headers[index], assets, source: "singleTileSection")
            }
            guard let wheel = wheelToRevealSection(viewport: viewport, section: bounds, heading: headingFrame,
                                                   assets: frames, count: count) else { return nil }
            return .clippedBelow(headers[index], grid: grid, knownContents: [grid, collection, groups[index]] + assets, wheel: wheel)
        case .complete:
            sectionProbe["stage"] = "complete"
            return .complete(headers[index], assets, source: "completeVisibleSection")
        }
    }
    func verifiedGridHit(at point: CGPoint, known: [AXUIElement]) -> AXUIElement? {
        var hit: AXUIElement?
        guard prepare(root), AXUIElementCopyElementAtPosition(root, Float(point.x), Float(point.y), &hit) == .success,
              let hit else { return nil }
        var node = hit
        var owner: pid_t = 0
        for _ in 0..<12 {
            guard AXUIElementGetPid(node, &owner) == .success, owner == pid else { return nil }
            if known.contains(where: { CFEqual($0, node) }) { return hit }
            if [kAXWindowRole, kAXSheetRole, kAXMenuRole, kAXScrollAreaRole].contains(role(node)) { return nil }
            guard let parent = attribute(node, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            node = unsafeBitCast(parent, to: AXUIElement.self)
        }
        return nil
    }
    func revealClippedBatch(_ grid: AXUIElement, expected: BatchHeader, library: String,
                            inWindow: (BatchHeader) -> Bool) throws {
        guard sectionScroll == "not_attempted" else { return }
        try checkTarget()
        let elements = try snapshot()
        guard let main = elements.first, id(main) == "MainWindow", sheets(main).isEmpty,
              try uniqueID("importAllItemsAction:", in: elements) == nil, !elements.contains(where: { role($0) == kAXProgressIndicatorRole }),
              let check = try completeVisibleBatch(in: elements, navigation: navigationBatchHeader(in: elements),
                                                  count: expected.count, library: library, inWindow: inWindow),
              case .clippedBelow(let header, let nowGrid, let known, let preferred) = check,
              header == expected, CFEqual(grid, nowGrid) else { return }
        var owner: pid_t = 0
        guard AXUIElementGetPid(grid, &owner) == .success, owner == pid, let viewport = frame(grid),
              let mainFrame = frame(main), CGPreflightPostEventAccess() else {
            sectionScroll = "uncertain_window_or_permission"; return
        }
        var probes: [[String: Any]] = []
        for wheel in wheelCandidates(preferred, viewport: viewport) where mainFrame.contains(wheel.point) {
            try checkTarget()
            let covered = topWindow(at: wheel.point)
            probes.append(["point": NSStringFromPoint(wheel.point), "windowPID": covered?.pid ?? -1, "windowNumber": covered?.number ?? 0])
            wheelProbe = ["probes": probes, "pixels": wheel.pixels]
            guard let window = covered, window.pid == pid, let hit = verifiedGridHit(at: wheel.point, known: known) else { continue }
            wheelProbe["point"] = NSStringFromPoint(wheel.point)
            wheelProbe["initialHitRole"] = role(hit); wheelProbe["initialHitIdentifier"] = id(hit)
            let event = try gridWheelEvent(wheel, window: window)
            try checkTarget()
            guard topWindow(at: wheel.point) == window, sheets(main).isEmpty,
                  let currentHit = verifiedGridHit(at: wheel.point, known: known), CFEqual(hit, currentHit)
            else { sectionScroll = "window_changed"; return }
            try checkTarget()
            sectionScroll = "sent_pixel_scroll_once"
            event.postToPid(pid)
            try checkTarget()
            return
        }
        sectionScroll = "no_uncovered_verified_grid_point"
    }
    func openFolderPreview(_ directory: URL, expectedCount: Int = 1) throws {
        try checkTarget()
        guard (try directory.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true,
              let bundle = app.bundleURL else {
            throw Failure("无法从导入项目页打开本批文件夹预览")
        }
        // Opening a folder requests the native review, even when it contains only one HEIC.
        // Opening individual files has different semantics and could bypass the target choice.
        let sem = DispatchSemaphore(value: 0)
        var receiver: NSRunningApplication?, openError: Error?
        NSWorkspace.shared.open([directory], withApplicationAt: bundle, configuration: photosOpenConfiguration(hide: hideForImport)) { result, error in
            receiver = result; openError = error; sem.signal()
        }
        guard sem.wait(timeout: .now() + min(30, max(0, deadline.timeIntervalSinceNow))) == .success,
              openError == nil, receiver?.processIdentifier == pid else {
            throw Failure("照片未能打开本批文件夹预览")
        }
        if hideForImport && !app.isHidden { app.hide() }
        let _: Bool = try wait(120,"照片未显示本批文件夹的预览") {
            let view = try self.snapshot()
            guard try self.uniqueID("importAllItemsAction:",in:view) != nil,
                  let toolbar = try self.uniqueID("UXNavigationControllerToolbar",in:view) else { return nil }
            let controls = try self.descendants(toolbar,limit:100,depth:2)
            let text = controls.filter { [kAXStaticTextRole,kAXTextFieldRole].contains(self.role($0)) }.flatMap(self.labels)
            return destinationLabelsAllowed(text,stagingName:directory.lastPathComponent) ? true : nil
        }
        // Ensure compact thumbnail zoom to avoid macOS 26B131 IIOIOSurfaceWrapper::copy_RGBA_10bit stride bug at max zoom
        if let viewNow = try? self.snapshot(),
           let zoomOutBtn = try? self.uniqueID("IPXToolbarItemIDZoomOut", in: viewNow),
           bool(zoomOutBtn, kAXEnabledAttribute) {
            try? self.press(zoomOutBtn)
        }
        // Critical: wait for Photos.app background threads to finish reading EXIF/QuickTime dates
        // of all 10-bit HEIC / MP4 files in this folder and dynamically re-sorting the preview grid!
        let settleSeconds = min(30.0, max(2.2, Double(expectedCount) * 0.08))
        try pause(settleSeconds)
    }
    func destination(stagingName: String, library: String, allowChange: Bool) throws {
        let expectedValues = try libraryValues(library)
        let elements = try snapshot()
        guard try uniqueID("importAllItemsAction:", in: elements) != nil,
              try uniqueID("IPXImportAssetsViewControllerAssetsView", in: elements) != nil,
              let toolbar = try uniqueID("UXNavigationControllerToolbar", in: elements) else { throw Failure("未定位唯一导入预览工具栏") }
        let controls = try descendants(toolbar, limit: 100, depth: 2)
        let text = controls.filter { [kAXStaticTextRole, kAXTextFieldRole].contains(role($0)) }.flatMap(labels)
        guard destinationLabelsAllowed(text, stagingName: stagingName) else { throw Failure("导入工具栏不是本次暂存目录") }
        let targets = controls.filter { node in
            [kAXPopUpButtonRole, kAXMenuButtonRole].contains(role(node)) && !["IPXToolbarItemIDSwitchLibrary", "AlbumsPopupButton"].contains(id(node)) && labels(node).contains(where: { ["你的图库", "个人图库", "Your Library", "Personal Library", "共享图库", "Shared Library"].contains($0) })
        }
        if targets.isEmpty && library == "personal" { return }
        guard targets.count == 1 else { throw Failure("找不到所选的图库目标") }
        let target = targets[0]
        let targetValue = string(target, kAXValueAttribute)
        let personalValues = ["你的图库", "个人图库", "Your Library", "Personal Library"]
        let sharedValues = ["共享图库", "Shared Library"]
        guard personalValues.contains(targetValue) || sharedValues.contains(targetValue) else { throw Failure("图库目标AXValue缺失或无法识别") }
        if expectedValues.contains(targetValue) { return }
        guard allowChange else { throw Failure("提交前图库目标与本次选择不符") }
        try press(target)
        let choice: AXUIElement = try wait(5, "所选图库菜单选项不可见；未提交") {
            // Never search the app root/menu bar: its View menu contains
            // identically named browse filters that do not change the target.
            let choice = try scopedLibraryMenuChoice(target, expectedValues: expectedValues, children: { self.nodes($0) },
                                                     role: { self.role($0) }, labels: { self.labels($0) })
            guard let choice, self.bool(choice, kAXEnabledAttribute) else { return nil }
            return choice
        }
        try press(choice)
        let _: Bool = try wait(5, "图库菜单已点击，但真实导入目标未变为所选图库；未提交") {
            try self.checkTarget()
            return expectedValues.contains(self.string(target, kAXValueAttribute)) ? true : nil
        }
        try destination(stagingName: stagingName, library: library, allowChange: false)
    }
    func inspectOrder(header: String, names: [String], count: Int) throws -> (Bool, String) {
        let allSections = try sectionHeaders()
        var sections = allSections.filter { $0.0.text == header }
        if sections.isEmpty, let expected = parseHeader(header),
           let navigation = try navigationBatchHeader(in: snapshot()), navigation == expected {
            // Locate the section by the full navigation batch's time, while
            // keeping its authoritative count. A viewport count is never total.
            sections = allSections.filter { $0.0.date == expected.date }
        }
        guard sections.count == 1 else { return (false, "目标批次节不可见或不唯一") }
        let assets = nodes(sections[0].1).filter { id($0).hasPrefix("mediaKind_asset") && role($0) != kAXButtonRole }
        guard assets.count == count else { return (false, "目标批次仅有\(assets.count)/\(count)项可读，虚拟列表不能抽样宣称全部通过") }
        var rows = [PhotoRow]()
        for asset in assets {
            try checkTime()
            guard let date = parsePhotoDate(string(asset, kAXDescriptionAttribute)),
                  let position = attribute(asset, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID() else { return (false, "项目日期或界面位置不可读") }
            var point = CGPoint.zero
            guard AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &point) else { return (false, "无法读取项目位置") }
            rows.append(PhotoRow(timeKey: date.0, minutePrecision: date.1, sourceIndex: sourceIndex(labels(asset), names: names), x: point.x, y: point.y))
        }
        return verifyOrder(rows, count: count)
    }
    func waitForBatch(count: Int, library: String, expectedNew: Int?, requested: BatchHeader? = nil,
                      inWindow: (BatchHeader) -> Bool) throws -> (header: String, source: String) {
        var stable = StableBatchReads<AXUIElement>(), didLocate = false
        return try wait(requested == nil ? 500 : 20, "未确认指定的唯一完整批次；请勿重复导入") {
            let elements = try self.snapshot()
            let previewGone = try self.uniqueID("importAllItemsAction:", in: elements) == nil
            let navigation = try self.navigationBatchHeader(in: elements)
            let progress = elements.contains { self.role($0) == kAXProgressIndicatorRole }
            var candidate: BatchHeader?, source = "navigation", assets: [AXUIElement] = []
            if previewGone, !progress {
                if let navigation, inWindow(navigation), requested == nil || requested == navigation,
                   acceptedNewBatchCount(navigation.count, total: count, expectedNew: expectedNew) {
                    candidate = navigation
                } else if expectedNew == nil || expectedNew == count,
                          let group = try self.completeVisibleBatch(in: elements, navigation: navigation, count: count,
                                                                    library: library, inWindow: inWindow) {
                    switch group {
                    case .complete(let header, let items, let evidence) where requested == nil || requested == header:
                        candidate = header; assets = items; source = evidence
                    case .clippedBelow(let header, let grid, _, _) where requested == nil || requested == header:
                        didLocate = true // Do not also position this grid using End.
                        try self.revealClippedBatch(grid, expected: header, library: library, inWindow: inWindow)
                    default: break
                    }
                }
            }
            if stable.record(header: candidate, source: source, assets: assets), let candidate { return (candidate.text, source) }
            if requested == nil, shouldLocateLatestBatch(previewGone: previewGone, freshNavigation: candidate != nil, hasProgress: progress, alreadyLocated: didLocate),
               let collection = try self.uniqueID("photos_collection_view", in: elements) {
                didLocate = true
                if try self.isSettable(collection, kAXFocusedAttribute) {
                    try self.set(collection, kAXFocusedAttribute, kCFBooleanTrue)
                    if self.bool(collection, kAXFocusedAttribute) { try self.key(.lastImportedItems) }
                }
            }
            return nil
        }
    }
    func dump() throws -> [[String: Any]] {
        let nodes = try snapshot()
        return nodes.enumerated().map { i, node in
            ["index": i, "id": id(node), "role": role(node), "title": string(node, kAXTitleAttribute), "description": string(node, kAXDescriptionAttribute), "value": string(node, kAXValueAttribute), "enabled": bool(node, kAXEnabledAttribute), "actions": actionNames(node), "childCount": self.nodes(node).count]
        }
    }
}

final class Runner {
    let request: Request
    let requestURL: URL
    let resultURL: URL
    let library: String
    let progressURL: URL?
    var submitted = false
    var lockFD: Int32 = -1
    var axDiagnostics: AXPhotos?
    init(_ request: Request, requestURL: URL) throws {
        self.request = request; self.requestURL = requestURL
        self.resultURL = URL(fileURLWithPath: request.resultPath).standardizedFileURL
        self.library = request.library ?? "personal"
        _ = try libraryValues(self.library)
        if let path = request.progressPath {
            let jobs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/PhotoFinish/jobs").standardizedFileURL
            self.progressURL = try validatedProgressURL(path, staging:request.staging,jobsRoot:jobs)
        } else { self.progressURL = nil }
        guard UUID(uuidString: request.nonce) != nil, request.resultPath.hasPrefix("/"), resultURL.deletingLastPathComponent() == requestURL.deletingLastPathComponent(), resultURL != requestURL else { throw Failure("请求nonce或结果文件路径不合法") }
    }
    deinit { if lockFD >= 0 { flock(lockFD, LOCK_UN); close(lockFD) } }
    func progress(_ phase: String, _ detail: String) throws {
        guard let url = progressURL else { return }
        let jobs = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/PhotoFinish/jobs")
        _ = try validatedProgressURL(url.path, staging: request.staging, jobsRoot: jobs)
        let value: [String: Any] = ["phase": phase, "detail": detail, "submitted": submitted,
                                    "targetLibrary": library, "updatedAt": ISO8601DateFormatter().string(from: Date())]
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]).write(to: url, options: .atomic)
    }
    func result(ok: Bool, protocolText: String = "", error: String = "", extra: [String: Any] = [:]) throws {
        var payload: [String: Any] = ["ok": ok, "nonce": request.nonce, "protocol": protocolText, "error": error, "submitted": submitted, "version": helperVersion]
        extra.forEach { payload[$0.key] = $0.value }
        if let diagnostics = axDiagnostics?.diagnosticPayload() {
            payload["axDiagnostics"] = diagnostics
            // Best-effort trace is confined to this request directory. A trace
            // failure must never alter submitted state or prevent its receipt.
            let traceURL = requestURL.deletingLastPathComponent().appendingPathComponent("ax-trace.json")
            do {
                let trace: [String: Any] = ["nonce": request.nonce, "version": helperVersion,
                                          "submitted": submitted, "diagnostics": diagnostics]
                try JSONSerialization.data(withJSONObject: trace, options: [.prettyPrinted, .sortedKeys]).write(to: traceURL, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: traceURL.path)
            } catch { payload["axTraceWriteError"] = String(error.localizedDescription.prefix(200)) }
        }
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: resultURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: resultURL.path)
    }
    func lock() throws {
        let directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Lucida")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        lockFD = Darwin.open(directory.appendingPathComponent("native-photos-helper.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard lockFD >= 0, flock(lockFD, LOCK_EX | LOCK_NB) == 0 else { throw Failure("另一项照片自动化任务仍在运行") }
    }
    func stage() throws -> (URL, Int, [String]) {
        guard let path = request.staging, path.hasPrefix("/"), let count = request.count, count > 0, count <= 100_000 else { throw Failure("暂存目录或数量不合法") }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw Failure("暂存目录不是普通目录") }
        let files = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]).filter { $0.lastPathComponent != ".DS_Store" }
        guard files.count == count else { throw Failure("暂存文件数量与任务不符") }
        for file in files {
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true,
                  safeHEICFilename(file.lastPathComponent) else { throw Failure("暂存目录含非标准本次HEIC") }
        }
        return (url, count, files.map(\.lastPathComponent).sorted())
    }
    func consumeImportRequest() throws {
        let marker = requestURL.deletingLastPathComponent().appendingPathComponent("consumed.marker")
        let fd = Darwin.open(marker.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
        guard fd >= 0 else {
            if errno == EEXIST { throw ReplayDetected() }
            throw Failure("无法持久化一次性导入请求标记：\(errno)")
        }
        defer { close(fd) }
        let data = Data((request.nonce + "\n" + ISO8601DateFormatter().string(from: Date()) + "\n").utf8)
        let written = data.withUnsafeBytes { bytes in Darwin.write(fd, bytes.baseAddress, bytes.count) }
        guard written == data.count, fsync(fd) == 0 else { throw Failure("一次性请求标记未完整保存；已停止且禁止重试") }
    }
    func run() throws {
        guard request.verificationMode == nil || request.verificationMode == "count" else {
            throw Failure("本版本仅支持导入张数核验")
        }
        // Consume before any result write or UI work. A duplicate launch must
        // never replace the first instance's pending or successful receipt.
        if submitsImport(request.mode) { try consumeImportRequest() }
        let trusted = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: false] as CFDictionary)
        let postAccess = CGPreflightPostEventAccess()
        if request.mode == "check-access" {
            try result(ok: trusted && postAccess, error: trusted && postAccess ? "" : "PhotoFinish Photos Helper尚无所需辅助功能/按键权限；未弹出授权提示", extra: ["axTrusted": trusted, "postEventAccess": postAccess, "readOnly": true])
            return
        }
        guard trusted, postAccess else { throw Failure("PhotoFinish Photos Helper尚无所需辅助功能/按键权限；未弹出授权提示") }
        guard supportedMode(request.mode) else { throw Failure("不支持的运行模式") }
        guard request.mode != "review-test" || request.progressPath == nil else { throw Failure("预览测试不能写入真实任务进度") }
        try lock()
        let ax = AXPhotos(deadline: Date().addingTimeInterval(request.mode.hasPrefix("cloud-") ? 45 : 680))
        axDiagnostics = ax
        try progress("opening", "后台准备原生导入预览")
        if request.mode == "cloud-status" {
            try result(ok:true,extra:ax.cloudStatus(showLibrary:false)); return
        }
        defer { ax.finishPresentation() }
        try ax.openPhotos()
        if request.mode == "cloud-check" {
            try result(ok:true,extra:ax.cloudStatus(showLibrary:true)); return
        }
        if request.mode == "close-preview" {
            try ax.ensureImportsPage()
            try result(ok: true, extra: ["readOnly": true, "closedPreview": true])
            return
        }
        if request.mode == "diagnose" {
            let dump = try ax.dump()
            let headers = try ax.sectionHeaders().map { ["text": $0.0.text, "count": $0.0.count, "date": ISO8601DateFormatter().string(from: $0.0.date)] as [String: Any] }
            var extra: [String: Any] = ["chrome": dump, "batchHeaders": headers, "readOnly": true]
            if let navigation = try ax.navigationBatchHeader(in: ax.snapshot()) {
                extra["navigationBatchHeader"] = ["text": navigation.text, "count": navigation.count,
                                                   "date": ISO8601DateFormatter().string(from: navigation.date)]
            }
            do {
                var sidebar = try ax.sidebarDiagnostic()
                extra["sidebarRows"] = sidebar.removeValue(forKey: "rows")
                extra["sidebarSummary"] = sidebar
            }
            catch { extra["sidebarError"] = error.localizedDescription }
            try result(ok: true, extra: extra); return
        }
        let (staging, count, names) = try stage()
        try ax.ensureNoSheet()
        if request.mode == "verify-batch" {
            if count == 1 { ax.expectedSingleAssetMinute = singleAssetMinute(staging.appendingPathComponent(names[0])) }
            try ax.ensureImportsPage()
            guard let text = request.batchHeader, let wanted = parseHeader(text), wanted.count == count else { throw Failure("批次标题不合法") }
            let proof = try ax.waitForBatch(count: count, library: library, expectedNew: count, requested: wanted) { $0.date == wanted.date }
            try result(ok: true, protocolText: confirmedCountProtocol(count, header: proof.header),
                       extra: ["readOnly": true, "countVerified": true, "count": count,
                               "batchHeader": proof.header, "batchEvidenceSource": proof.source,
                               "verificationMode": "count", "orderCheckRequested": false]); return
        }
        try progress("selecting", "准备导入本批 HEIC")
        try ax.openFolderPreview(staging, expectedCount: count)
        try ax.destination(stagingName: staging.lastPathComponent, library: library, allowChange: true)
        let button = try ax.batchImportButton(stagingName: staging.lastPathComponent, library: library)
        if request.mode == "review-test" {
            try result(ok: true, protocolText: "PHOTO_FINISH_REVIEW_READY", extra: [
                "importButton": ax.id(button), "previewOnly": true, "targetLibrary": library, "count": count])
            return
        }
        guard submitsImport(request.mode) else { throw Failure("此运行模式不能提交导入") }
        let timestamp = ISO8601DateFormatter()
        timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let submittedAt = timestamp.string(from: Date())
        try ax.press(button)
        submitted = true
        try ax.confirmScopedSheet(textMatches:["重复","已导入","duplicate","already imported"],
            buttons:["仍然导入","导入","导入重复项目","Import","Import Duplicate","Import Anyway"],
            allTitles:["应用到所有重复项目","应用到所有重复项","Apply to All Duplicates"])
        try progress("submitted", "已将本批文件交给照片 App")
        try result(ok:true,protocolText:"PHOTO_FINISH_SUBMITTED",extra:[
            "targetLibrary":library,"count":count,"submittedAt":submittedAt])

    }
}

func selfTest() throws {
    var passed = 0
    func check(_ value: @autoclosure () -> Bool, _ name: String) throws { guard value() else { throw Failure("SELF TEST FAILED: \(name)") }; passed += 1 }
    let configuration = photosOpenConfiguration()
    try check(!configuration.activates && configuration.hides && !photosOpenConfiguration(hide: false).hides && !configuration.createsNewApplicationInstance
              && !configuration.allowsRunningApplicationSubstitution && !configuration.promptsUserIfNeeded,
              "open the exact Photos application without creating another instance or prompting")
    let noWindows = AXPhotos(deadline: Date().addingTimeInterval(15))
    noWindows.storeWindowProbe(["state": "empty"], sources: [["state": "value"]])
    noWindows.storeWindowProbe(["state": "unreadable"], sources: Array(repeating: ["state": "deadline"], count: 4))
    try check((noWindows.diagnosticPayload()["lastWindowProbe"] as? [String: String])?["state"] == "empty",
              "an expired final poll preserves the last observed empty window list")
    noWindows.storeWindowProbe(["state": "unreadable"], sources: [["state": "error"]])
    try check((noWindows.diagnosticPayload()["lastWindowProbe"] as? [String: String])?["state"] == "unreadable",
              "an actual later AX error remains visible")
    let window = MainWindowIdentity(pid: 123, role: "AXWindow", identifier: "MainWindow", unreadable: false)
    let foreignWindow = MainWindowIdentity(pid: 456, role: "AXWindow", identifier: "MainWindow", unreadable: false)
    let sheetWindow = MainWindowIdentity(pid: 123, role: "AXSheet", identifier: "MainWindow", unreadable: false)
    let unrelatedWindow = MainWindowIdentity(pid: 123, role: "AXWindow", identifier: "Preferences", unreadable: false)
    let unknownWindow = MainWindowIdentity(pid: nil, role: nil, identifier: nil, unreadable: true)
    let failedWindow = MainWindowIdentity(pid: 123, role: nil, identifier: nil, unreadable: true)
    let panel = MainWindowIdentity(pid: 123, role: kAXWindowRole, identifier: "InfoPanel", unreadable: false)
    let menuBar = MainWindowIdentity(pid: 123, role: kAXMenuBarRole, identifier: nil, unreadable: false)
    let panelProbe: [[String: Any]] = [
        ["attribute": kAXWindowsAttribute, "state": "value", "count": 1],
        ["attribute": kAXMainWindowAttribute, "state": "no_value"],
        ["attribute": kAXFocusedWindowAttribute, "state": "value", "count": 1],
        ["attribute": kAXChildrenAttribute, "state": "value", "count": 2],
    ]
    try check(lonePhotosInfoPanel([menuBar, panel], pid: 123, sources: panelProbe, malformed: false) == 1,
              "only the fully enumerated InfoPanel plus menu bar permits Window menu recovery")
    for candidates in [[menuBar], [panel, panel], [menuBar, sheetWindow], [menuBar, unrelatedWindow],
                       [menuBar, foreignWindow], [menuBar, panel, unknownWindow], [menuBar, failedWindow]] {
        try check(lonePhotosInfoPanel(candidates, pid: 123, sources: panelProbe, malformed: false) == nil,
                  "missing, foreign, additional or unknown window blocks recovery")
    }
    for (index, replacement) in [(0, ["attribute": kAXWindowsAttribute, "state": "value", "count": 2] as [String: Any]),
                                 (1, panelProbe[2]), (2, ["attribute": kAXFocusedWindowAttribute, "state": "error"])] {
        var changed = panelProbe; changed[index] = replacement
        try check(lonePhotosInfoPanel([menuBar, panel], pid: 123, sources: changed, malformed: false) == nil,
                  "wrong count, repeated source or partial read disallows recovery")
    }
    try check(lonePhotosInfoPanel([menuBar, panel], pid: 123, sources: panelProbe, malformed: true) == nil,
              "a malformed enumeration disallows recovery")
    try check(infoPanelHasNoDialog([kAXGroupRole, kAXButtonRole], sheetCount: 0),
              "normal info panel content is eligible after a complete sheets check")
    for roles in [[kAXSheetRole], [kAXUnknownRole], [kAXWindowRole], [nil]] as [[String?]] {
        try check(!infoPanelHasNoDialog(roles, sheetCount: 0), "a nested or unreadable window blocks recovery")
    }
    try check(!infoPanelHasNoDialog([], sheetCount: 1), "an attached sheet blocks Window menu recovery")
    let showPhotos = (kAXMenuItemRole, "makeKeyAndOrderFront:", "照片")
    let showInfo = (kAXMenuItemRole, "makeKeyAndOrderFront:", "信息")
    let imports = (kAXMenuItemRole, "makeKeyAndOrderFront:", "导入项目")
    let otherCommand = (kAXMenuItemRole, "differentAction:", "照片")
    let menuIndex = try photosWindowMenuTarget([showInfo, imports, showPhotos, otherCommand])
    try check(menuIndex == 2, "only the actual localized Photos main window action is eligible")
    let englishMenuIndex = try photosWindowMenuTarget([(kAXMenuItemRole, "makeKeyAndOrderFront:", "Photos")])
    try check(englishMenuIndex == 0, "English Photos Window item has the same exact action")
    for entries in [[showInfo, imports, otherCommand], [showPhotos, showPhotos], [(kAXButtonRole, "makeKeyAndOrderFront:", "照片")]] {
        let rejected = (try? photosWindowMenuTarget(entries)) == nil
        try check(rejected, "absent, ambiguous or unrelated Window commands cannot be invoked")
    }
    let duplicateReferences = deduplicated([1, 1, 1, 1], equal: ==)
    try check(duplicateReferences == [1], "same window from four sources is deduplicated")
    try check(mainWindowSelection(duplicateReferences.map { _ in window }, photosPID: 123,
                                  enumerationReadable: true, malformed: false) == .selected(0), "deduplicated exact main window accepted")
    try check(mainWindowSelection([window, window], photosPID: 123, enumerationReadable: true, malformed: false) == .ambiguous,
              "two different window references with MainWindow identity rejected")
    try check(mainWindowSelection([foreignWindow, sheetWindow, unrelatedWindow, window], photosPID: 123,
                                  enumerationReadable: true, malformed: false) == .selected(3), "foreign PID sheet and wrong ID cannot become main window")
    try check(mainWindowSelection([foreignWindow, sheetWindow, unrelatedWindow], photosPID: 123,
                                  enumerationReadable: true, malformed: false) == .empty, "no arbitrary first-window fallback")
    try check(mainWindowSelection([], photosPID: 123, enumerationReadable: true, malformed: false) == .empty,
              "successful empty enumeration is explicitly empty")
    try check(mainWindowSelection([], photosPID: 123, enumerationReadable: false, malformed: false) == .unreadable,
              "failed enumeration is not an empty window list")
    try check(mainWindowSelection([window], photosPID: 123, enumerationReadable: false, malformed: false) == .unreadable,
              "focused-only candidate cannot prove uniqueness after both enumerations fail")
    try check(mainWindowSelection([window], photosPID: 123, enumerationReadable: true, malformed: true) == .unreadable,
              "mixed malformed array or wrong attribute type prevents selection")
    try check(mainWindowSelection([window, unknownWindow], photosPID: 123, enumerationReadable: true, malformed: false) == .unreadable,
              "unknown owner candidate is not silently ignored")
    try check(mainWindowSelection([window, failedWindow], photosPID: 123, enumerationReadable: true, malformed: false) == .unreadable,
              "unreadable same-process candidate cannot hide another main window")
    try check(mainWindowSelection([window], photosPID: 0, enumerationReadable: true, malformed: false) == .unreadable,
              "invalid expected process identity is rejected")
    try check(mainWindowSelection([window], photosPID: 123, enumerationReadable: true, malformed: false) == .selected(0),
              "one readable enumeration supports alternate main-window source")
    try check(axReadState(.success, hasValue: true) == "value" && axReadState(.success, hasValue: false) == "empty",
              "successful nil value is distinct from a populated attribute")
    try check(axReadState(.noValue, hasValue: false) == "no_value" && axReadState(.attributeUnsupported, hasValue: false) == "unsupported",
              "optional unavailable attributes retain exact status")
    try check(axReadState(.cannotComplete, hasValue: false) == "error" && axErrorName(.cannotComplete) == "cannotComplete",
              "messaging timeout is a recorded AX error not an empty list")
    try check(axErrorName(.invalidUIElement) == "invalidUIElement" && axErrorName(.apiDisabled) == "apiDisabled",
              "invalid references and disabled accessibility retain diagnostic cause")
    try check(AXAttributeRead(value: nil, state: "unsupported", error: .attributeUnsupported).optionalMissing,
              "unsupported identifier is a nonmatch rather than fabricated MainWindow")
    try check(!AXAttributeRead(value: nil, state: "deadline", error: nil).optionalMissing,
              "probe deadline cannot be treated as optional attribute absence")
    let diagnostics = AXPhotos(deadline: .distantFuture)
    for _ in 0..<40 { diagnostics.recordAXIssue("read", attribute: "AXWindows", state: "error", error: .cannotComplete) }
    let diagnosticPayload = diagnostics.diagnosticPayload()
    try check(diagnosticPayload["axErrorCount"] as? Int == 40 && (diagnosticPayload["recentAXErrors"] as? [[String: Any]])?.count == 16,
              "error history is bounded while retaining total count")
    for _ in 0..<50 {
        diagnostics.recordAXIssue("read", attribute: "AXTitle", state: "unsupported", error: .attributeUnsupported)
        diagnostics.recordAXIssue("read", attribute: "AXHelp", state: "no_value", error: .noValue)
    }
    let separatedDiagnostics = diagnostics.diagnosticPayload()
    try check(separatedDiagnostics["axFailureCount"] as? Int == 40 && separatedDiagnostics["axExpectedMissingCount"] as? Int == 100,
              "optional missing properties are counted separately from transport and malformed errors")
    let severe = separatedDiagnostics["recentAXFailures"] as? [[String: Any]]
    try check(severe?.count == 16 && severe?.last?["error"] as? String == "cannotComplete",
              "routine missing properties cannot evict recent messaging failures")
    let pureTraceDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("PhotoFinish-pure-window-test-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: pureTraceDirectory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: pureTraceDirectory) }
    let pureResult = pureTraceDirectory.appendingPathComponent("result.json")
    try check(cloudPhase("正在将33个项目同步到iCloud · 暂停") == "pending", "pause action is not a paused upload")
    try check(cloudPhase("已暂停与iCloud同步") == "paused", "paused because of Low Data Mode")
    try check(cloudPhase("Synced with iCloud") == "synced", "cloud completion")
    let pureRequest = Request(mode: "diagnose", staging: nil, count: nil, batchHeader: nil,
                              resultPath: pureResult.path, nonce: UUID().uuidString, library: "personal", progressPath: nil, verificationMode: "count")
    let pureRunner = try Runner(pureRequest, requestURL: pureTraceDirectory.appendingPathComponent("request.json"))
    pureRunner.axDiagnostics = diagnostics
    try pureRunner.result(ok: false, error: "pure mock window error")
    let pureReceipt = try JSONSerialization.jsonObject(with: Data(contentsOf: pureResult)) as! [String: Any]
    let traceURL = pureTraceDirectory.appendingPathComponent("ax-trace.json")
    let pureTrace = try JSONSerialization.jsonObject(with: Data(contentsOf: traceURL)) as! [String: Any]
    try check(pureReceipt["submitted"] as? Bool == false && pureReceipt["axDiagnostics"] != nil,
              "pre-submit failure receipt retains exact state and stored diagnostics")
    try check(pureTrace["nonce"] as? String == pureRequest.nonce && pureTrace["submitted"] as? Bool == false,
              "trace is scoped to this request identity")
    let pureReceiptData = try Data(contentsOf: pureResult)
    try check(pureReceiptData.count < 16384, "bounded diagnostic receipt remains below bridge size ceiling")
    try FileManager.default.removeItem(at: traceURL)
    try FileManager.default.createDirectory(at: traceURL, withIntermediateDirectories: false)
    pureRunner.submitted = true
    try pureRunner.result(ok: false, error: "pure post-submit failure")
    let traceFailureReceipt = try JSONSerialization.jsonObject(with: Data(contentsOf: pureResult)) as! [String: Any]
    try check(traceFailureReceipt["submitted"] as? Bool == true && traceFailureReceipt["axTraceWriteError"] != nil,
              "trace failure never changes submitted state or prevents main receipt")
    try check(safeHEICFilename("DSC04305_DeepPrimeXD3.heic"), "model filename needs no sequence prefix")
    try check(safeHEICFilename("DSC04305_DeepPrime3.heic"), "DeepPRIME3 filename retained")
    try check(safeHEICFilename("000001_DSC04305.heic"), "old staging remains readable")
    try check(!safeHEICFilename("._DSC04305.heic") && !safeHEICFilename("../DSC04305.heic"), "sidecar and path rejected")
    let countOnly = try confirmedCountProtocol(159, header: "导入于2026年11月2日 22:13 159个项目")
    try check(countOnly.hasPrefix("PHOTO_FINISH_IMPORTED_COUNT\t159\t") && !countOnly.contains("顺序"), "count receipt independent of virtualized assets")
    var wrongCountRejected = false
    do { _ = try confirmedCountProtocol(159, header: "导入于2026年11月2日 22:13 20个项目") } catch { wrongCountRejected = true }
    try check(wrongCountRejected, "viewport count cannot certify full batch")
    try check(acceptedNewBatchCount(163, total: 163, expectedNew: nil), "whole batch accepted from exact post-submit title")
    try check(acceptedNewBatchCount(4, total: 163, expectedNew: nil), "unknown preview allows real partial new batch without timeout")
    try check(acceptedNewBatchCount(4, total: 163, expectedNew: 4), "explicit new preview matches real partial batch")
    try check(!acceptedNewBatchCount(4, total: 163, expectedNew: 163), "explicit preview count disagreement rejected")
    try check(!acceptedNewBatchCount(164, total: 163, expectedNew: nil) && !acceptedNewBatchCount(0, total: 163, expectedNew: nil),
              "unrelated larger batch and zero batch rejected")
    let personal = try libraryValues("personal"), shared = try libraryValues("shared")
    try check(personal.contains("你的图库") && !personal.contains("共享图库"), "personal target exact")
    try check(shared.contains("共享图库") && !shared.contains("你的图库"), "shared target exact")
    var rejectedLibrary = false
    do { _ = try libraryValues("both") } catch { rejectedLibrary = true }
    try check(rejectedLibrary, "ambiguous library rejected")
    try check(supportedMode("review-test") && !submitsImport("review-test"), "preview test cannot submit")
    try check(submitsImport("import") && !submitsImport("verify-batch") && !submitsImport("diagnose"), "only import mode can submit")
    try check(!supportedMode("unknown") && !submitsImport("unknown"), "unknown mode cannot submit")
    try check(PhotosKey.lastImportedItems.code == 119 && PhotosKey.lastImportedItems.flags.isEmpty, "imports navigation key")
    let largeColumn: [Int: [Int]] = [0: [1, 2, 3, 4], 1: Array(1000..<20000), 2: [5, 6]]
    var expanded = Set<Int>()
    let chrome = try filePanelControls(0, isFileView: { $0 == 1 }, children: { node in
        expanded.insert(node); return largeColumn[node] ?? []
    })
    try check(Set(chrome) == Set(0...6) && !expanded.contains(1) && expanded.count == 6,
              "column ancestors and 19000 file rows never enter the panel control traversal")
    var tooMany = false
    do { _ = try filePanelControls(0, isFileView: { _ in false }, children: { largeColumn[$0] ?? [] }) }
    catch { tooMany = true }
    try check(tooMany, "an oversized unrecognized panel branch cannot yield a partial match")
    var incompletePanel = false
    do {
        _ = try filePanelControls(0, isFileView: { $0 == 1 }, children: { node in
            if node == 4 { throw Failure("unreadable child list") }
            return largeColumn[node] ?? []
        })
    } catch { incompletePanel = true }
    try check(incompletePanel, "unreadable panel control branches fail closed after earlier matches")
    var panelReads = 0, panelPauses = 0
    let refreshed = try completePanelSnapshot(deadline: .distantFuture, pause: { panelPauses += 1 }) { first, _ in
        panelReads += 1
        return try filePanelControls(first ? 10 : 20, isFileView: { node in
            if node == 12 { throw ExpiredPanelReference(attribute: "AXIdentifier") }
            return false
        }, children: { node in [10: [11, 12], 20: [21]][node] ?? [] })
    }
    try check(refreshed == [20, 21] && panelReads == 2 && panelPauses == 1,
              "stale identifier discards earlier controls and takes a fresh complete sheet snapshot")
    panelReads = 0; panelPauses = 0
    do {
        let _: [Int] = try completePanelSnapshot(deadline: .distantFuture, pause: { panelPauses += 1 }) { _, _ in
            panelReads += 1; throw ExpiredPanelReference(attribute: "AXChildren")
        }
    } catch is ExpiredPanelReference {}
    try check(panelReads == 3 && panelPauses == 2, "persistent stale panel fails after two read-only retries")
    panelReads = 0; panelPauses = 0
    do {
        let _: [Int] = try completePanelSnapshot(deadline: .distantFuture, pause: { panelPauses += 1 }) { _, _ in
            panelReads += 1; throw Failure("invalid attribute type")
        }
    } catch is Failure {}
    try check(panelReads == 1 && panelPauses == 0, "other panel errors fail immediately")
    struct SortNode {
        let id: String
        let role: String
        let token: Int
        var children: [SortNode] = []
    }
    try check(attributeText(NSAttributedString(string: "导入项目")) == "导入项目", "attributed accessibility labels preserve text")
    try check(attributeText("Imports") == "Imports" && attributeText(nil).isEmpty, "plain and missing accessibility labels")
    try check(importsRowMatches(["下载", "导入项目"], directTextLabels: []), "imports row matches real value among other labels")
    try check(importsRowMatches([], directTextLabels: ["Imports"]), "imports row matches direct child text")
    try check(!importsRowMatches(["我的导入项目", "Imports backup"], directTextLabels: []), "imports row requires exact labels")
    let exactRow = try uniqueImportsRow([["图库"], ["下载", "导入项目"]], labels: { $0 }, directTextLabels: { _ in [] })
    try check(exactRow == ["下载", "导入项目"], "imports row selects sole exact match")
    var missingRowError = ""
    do { _ = try uniqueImportsRow([["图库"]], labels: { $0 }, directTextLabels: { _ in [] }) }
    catch { missingRowError = error.localizedDescription }
    try check(missingRowError.hasPrefix("未找到导入项目"), "zero imports matches have missing error")
    var duplicateRowError = ""
    do { _ = try uniqueImportsRow([["导入项目"], ["Imports"]], labels: { $0 }, directTextLabels: { _ in [] }) }
    catch { duplicateRowError = error.localizedDescription }
    try check(duplicateRowError.contains("不唯一") && duplicateRowError.contains("2"), "duplicate imports matches rejected with count")
    let visibleRow = try uniqueImportsRow([["导入项目", "pinned"], ["Imports", "below-scroll"]], labels: { $0 }, directTextLabels: { _ in [] }, visible: { $0.contains("pinned") })
    try check(visibleRow.contains("pinned"), "duplicate routes select the sole visible row")
    var twoVisibleRejected = false
    do { _ = try uniqueImportsRow([["导入项目"], ["Imports"]], labels: { $0 }, directTextLabels: { _ in [] }, visible: { _ in true }) }
    catch { twoVisibleRejected = true }
    try check(twoVisibleRejected, "two visible imports rows remain ambiguous")
    var noVisibleRejected = false
    do { _ = try uniqueImportsRow([["导入项目"], ["Imports"]], labels: { $0 }, directTextLabels: { _ in [] }, visible: { _ in false }) }
    catch { noVisibleRejected = true }
    try check(noVisibleRejected, "duplicate routes without visible evidence do not pick first")
    let importsText = SortNode(id: "导入项目", role: kAXStaticTextRole, token: 12)
    let importsCell = SortNode(id: "", role: kAXCellRole, token: 13, children: [importsText])
    let importsRow = SortNode(id: "", role: kAXRowRole, token: 14, children: [importsCell])
    let cellText = scopedRowTextLabels(importsRow, children: { $0.children }, role: { $0.role }, labels: { [$0.id] })
    try check(importsRowMatches([], directTextLabels: cellText), "imports row matches row-cell-text hierarchy")
    let nestedGroup = SortNode(id: "", role: kAXGroupRole, token: 15, children: [importsText])
    let unrelatedRow = SortNode(id: "", role: kAXRowRole, token: 16, children: [nestedGroup])
    let unrelatedText = scopedRowTextLabels(unrelatedRow, children: { $0.children }, role: { $0.role }, labels: { [$0.id] })
    try check(!importsRowMatches([], directTextLabels: unrelatedText), "sidebar matching does not descend unrelated groups")
    let tooDeepCell = SortNode(id: "", role: kAXCellRole, token: 17, children: [nestedGroup])
    let tooDeepRow = SortNode(id: "", role: kAXRowRole, token: 18, children: [tooDeepCell])
    let tooDeepText = scopedRowTextLabels(tooDeepRow, children: { $0.children }, role: { $0.role }, labels: { [$0.id] })
    try check(!importsRowMatches([], directTextLabels: tooDeepText), "sidebar matching stops after cell direct text")
    let personalChoice = SortNode(id: "你的图库", role: kAXMenuItemRole, token: 19)
    let sharedChoice = SortNode(id: "共享图库", role: kAXMenuItemRole, token: 20)
    let targetMenu = SortNode(id: "", role: kAXMenuRole, token: 21, children: [personalChoice, sharedChoice])
    let targetPopup = SortNode(id: "destination", role: kAXPopUpButtonRole, token: 22, children: [targetMenu])
    func targetChoice(_ target: SortNode) throws -> SortNode? {
        try scopedLibraryMenuChoice(target, expectedValues: ["共享图库"], children: { $0.children }, role: { $0.role }, labels: { [$0.id] })
    }
    let popupChoice = try targetChoice(targetPopup)
    try check(popupChoice?.token == 20, "library choice stays inside target popup menu")
    let emptyTarget = SortNode(id: "destination", role: kAXPopUpButtonRole, token: 23)
    let emptyChoice = try targetChoice(emptyTarget)
    try check(emptyChoice == nil, "missing target menu does not fall back to app browse menu")
    let nonMenuChoice = try targetChoice(SortNode(id: "destination", role: kAXPopUpButtonRole, token: 24, children: [sharedChoice]))
    try check(nonMenuChoice == nil, "library choice requires target-owned menu role")
    var duplicateTargetMenus = false
    do { _ = try targetChoice(SortNode(id: "destination", role: kAXPopUpButtonRole, token: 25, children: [targetMenu, targetMenu])) }
    catch { duplicateTargetMenus = true }
    try check(duplicateTargetMenus, "multiple target popup menus rejected")
    var duplicateTargetChoices = false
    let duplicateChoiceMenu = SortNode(id: "", role: kAXMenuRole, token: 26, children: [sharedChoice, sharedChoice])
    do { _ = try targetChoice(SortNode(id: "destination", role: kAXPopUpButtonRole, token: 27, children: [duplicateChoiceMenu])) }
    catch { duplicateTargetChoices = true }
    try check(duplicateTargetChoices, "multiple matching target choices rejected")
    let fm = FileManager.default
    let fixture = fm.temporaryDirectory.appendingPathComponent("PhotoFinish-progress-selftest-" + UUID().uuidString)
    defer { try? fm.removeItem(at: fixture) }
    let jobs = fixture.appendingPathComponent("jobs")
    let first = jobs.appendingPathComponent(UUID().uuidString.lowercased())
    let second = jobs.appendingPathComponent(UUID().uuidString.lowercased())
    let stage = first.appendingPathComponent("photos-selection/photos-import")
    let secondStage = second.appendingPathComponent("photos-selection/photos-import")
    try fm.createDirectory(at: stage, withIntermediateDirectories: true)
    try fm.createDirectory(at: secondStage, withIntermediateDirectories: true)
    let progress = first.appendingPathComponent("native-import-progress.json")
    func rejectsProgress(_ path: String, _ staging: String?, root: URL? = nil) -> Bool {
        do { _ = try validatedProgressURL(path, staging: staging, jobsRoot: root ?? jobs); return false }
        catch { return true }
    }
    let validProgress = try validatedProgressURL(progress.path, staging: stage.path, jobsRoot: jobs)
    try check(validProgress == progress.standardizedFileURL, "progress accepts matching job")
    let namedStage = stage.deletingLastPathComponent().appendingPathComponent("PhotoFinish-" + first.lastPathComponent)
    try fm.createDirectory(at: namedStage, withIntermediateDirectories: false)
    try check(!rejectsProgress(progress.path, namedStage.path), "progress accepts this job's distinct preview name")
    try check(rejectsProgress(progress.path, secondStage.deletingLastPathComponent().appendingPathComponent(namedStage.lastPathComponent).path), "wrong parent does not identify this preview")

    try Data("{}".utf8).write(to: progress)
    try check(!rejectsProgress(progress.path, stage.path), "progress accepts regular prior receipt")
    try check(rejectsProgress(second.appendingPathComponent("native-import-progress.json").path, stage.path), "progress rejects another job")
    try check(rejectsProgress(progress.path, nil), "progress requires staging identity")
    try check(rejectsProgress("native-import-progress.json", stage.path), "progress rejects relative path")
    try check(rejectsProgress(first.appendingPathComponent("manifest.json").path, stage.path), "progress rejects other filename")
    try fm.removeItem(at: progress)
    let external = fixture.appendingPathComponent("outside.json")
    try Data("untouched".utf8).write(to: external)
    try fm.createSymbolicLink(at: progress, withDestinationURL: external)
    try check(rejectsProgress(progress.path, stage.path), "progress rejects file symlink")
    try fm.removeItem(at: progress)
    try fm.createSymbolicLink(at: progress, withDestinationURL: fixture.appendingPathComponent("missing.json"))
    try check(rejectsProgress(progress.path, stage.path), "progress rejects dangling file symlink")
    try fm.removeItem(at: progress)
    let linkedJob = jobs.appendingPathComponent(UUID().uuidString.lowercased())
    try fm.createSymbolicLink(at: linkedJob, withDestinationURL: first)
    try check(rejectsProgress(linkedJob.appendingPathComponent("native-import-progress.json").path,
                             linkedJob.appendingPathComponent("photos-selection/photos-import").path), "progress rejects linked job directory")
    try fm.removeItem(at: second.appendingPathComponent("photos-selection"))
    try fm.createSymbolicLink(at: second.appendingPathComponent("photos-selection"), withDestinationURL: first.appendingPathComponent("photos-selection"))
    try check(rejectsProgress(second.appendingPathComponent("native-import-progress.json").path, secondStage.path), "progress rejects linked selection directory")
    let linkedRoot = fixture.appendingPathComponent("linked-jobs")
    try fm.createSymbolicLink(at: linkedRoot, withDestinationURL: jobs)
    try check(rejectsProgress(linkedRoot.appendingPathComponent(first.lastPathComponent + "/native-import-progress.json").path,
                             linkedRoot.appendingPathComponent(first.lastPathComponent + "/photos-selection/photos-import").path,
                             root: linkedRoot), "progress rejects linked jobs root")
    try fm.removeItem(at: stage)
    try fm.createSymbolicLink(at: stage, withDestinationURL: fixture)
    try check(rejectsProgress(progress.path, stage.path), "progress rejects linked staging directory")
    let untouched = try String(contentsOf: external, encoding: .utf8)
    try check(untouched == "untouched", "progress validation leaves unrelated files untouched")
    let h = parseHeader("导入于2026年11月2日 02:37 1个项目")!
    try check(h.count == 1, "single header")
    try check(parseHeader("导入于2026年10月30日 23:54 2,212个项目")?.count == 2212, "comma count")
    try check(parseHeader("导入于2026年11月2日02:37 1个项目") != nil, "no space before time")
    try check(parseHeader("导入于2026年13月2日 02:37 1个项目") == nil, "invalid calendar")
    try check(parseHeader("导入于2026年11月2日 02:37 0个项目") == nil, "zero count")
    try check(nextMinute(after: h.date) == h.date.addingTimeInterval(60), "strict next minute")
    try check(!freshHeader(h, fence: h.date.addingTimeInterval(60), submitted: h.date, now: h.date, count: 1, before: []), "pre-existing minute rejected")
    try check(freshHeader(h, fence: h.date, submitted: h.date, now: h.date.addingTimeInterval(20), count: 1, before: []), "fresh header accepted")
    try check(!freshHeader(h, fence: h.date, submitted: h.date, now: h.date, count: 2, before: []), "count mismatch")
    try check(!freshHeader(h, fence: h.date, submitted: h.date, now: h.date, count: 1, before: [h.text]), "baseline header rejected")
    let birdBatch = parseHeader("导入于2026年11月4日 13:52 75个项目")!
    let newSingle = parseHeader("导入于2026年11月4日 14:41 1个项目")!
    let truncated = parseHeader("导入于2026年11月4日 14:41 10个项目")!
    let newWindow = { (header: BatchHeader) in header.date == newSingle.date }
    try check(completeSectionIndex([birdBatch, newSingle], navigation: birdBatch, count: 1, inWindow: newWindow) == 1,
              "stale navigation can coexist with the unique new full group")
    try check(completeSectionIndex([birdBatch, truncated], navigation: birdBatch, count: 75, inWindow: newWindow) == nil,
              "partial section count cannot stand in for a larger request")
    try check(completeSectionIndex([newSingle, newSingle], navigation: birdBatch, count: 1, inWindow: newWindow) == nil,
              "a duplicate fresh group is ambiguous")
    try check(completeSectionIndex([newSingle, truncated], navigation: birdBatch, count: 1, inWindow: newWindow) == nil,
              "a second fresh group of a different size is still ambiguous")
    try check(completeSectionIndex([newSingle], navigation: truncated, count: 1, inWindow: newWindow) == nil,
              "a newer authoritative navigation count excludes a partial view of it")
    let gridFrame = CGRect(x: 10, y: 10, width: 550, height: 430)
    let sectionFrame = CGRect(x: 30, y: 250, width: 450, height: 156)
    let headerFrame = CGRect(x: 30, y: 250, width: 350, height: 32)
    let assetFrame = CGRect(x: 30, y: 295, width: 100, height: 100)
    try check(batchVisibility(viewport: gridFrame, section: sectionFrame, heading: headerFrame, assets: [assetFrame], count: 1) == .complete,
              "complete section, native heading and one whole photo fit in the imports grid")
    try check(batchVisibility(viewport: gridFrame, section: sectionFrame, heading: headerFrame, assets: [assetFrame], count: 75) == .incomplete,
              "exact visible item count is mandatory")
    try check(batchVisibility(viewport: gridFrame, section: sectionFrame.union(gridFrame), heading: headerFrame, assets: [assetFrame], count: 1) == .incomplete,
              "a virtualized section at the top viewport edge cannot prove completeness")
    try check(batchVisibility(viewport: gridFrame, section: sectionFrame.insetBy(dx: 0, dy: -80), heading: headerFrame, assets: [assetFrame], count: 1) == .clippedBelow,
              "a section extending below the grid cannot establish the batch")
    try check(batchVisibility(viewport: gridFrame, section: sectionFrame, heading: headerFrame,
                              assets: [assetFrame.offsetBy(dx: 0, dy: 35)], count: 1) == .incomplete,
              "a clipped single asset cannot certify a batch")
    let observedGridRect = CGRect(x: 216, y: 116, width: 1296, height: 783)
    let observedSectionRect = CGRect(x: 0, y: 800.40000000281725, width: 1512, height: 181.5)
    let observedHeadingRect = CGRect(x: 227, y: 808.90000000281725, width: 224, height: 16)
    let observedAssetRect = CGRect(x: 215.99999745686847, y: 839.40000000281725, width: 142.66667175292969, height: 142.5)
    func observedStatus(shift: CGFloat, assetShiftX: CGFloat = 0, count: Int = 1) -> SectionVisibility {
        batchVisibility(viewport: observedGridRect, section: observedSectionRect.offsetBy(dx: 0, dy: shift),
                        heading: observedHeadingRect.offsetBy(dx: 0, dy: shift),
                        assets: [observedAssetRect.offsetBy(dx: assetShiftX, dy: shift)], count: count)
    }
    try check(observedStatus(shift: 0) == .clippedBelow, "actual clipped single test photo permits positioning but cannot confirm")
    try check(batchVisibility(viewport: observedGridRect,
                              section: CGRect(x: 0, y: 800.7, width: 1512, height: 181.3),
                              heading: observedHeadingRect.offsetBy(dx: 0, dy: 0.3),
                              assets: [observedAssetRect.offsetBy(dx: 0, dy: 0.3)], count: 1) == .clippedBelow,
              "subpixel section height rounding still permits positioning the clipped last row")
    try check(observedStatus(shift: -100) == .complete, "complete shifted section tolerates sidebar layout and subpixel asset x")
    try check(observedStatus(shift: -100, assetShiftX: -1) == .incomplete, "a real horizontal crop cannot confirm")
    try check(observedStatus(shift: 0, count: 75) == .incomplete, "a partial set of photo references cannot trigger scroll")
    try check(observedStatus(shift: -695) == .incomplete, "a section above the viewport cannot trigger downward scrolling")
    guard let wheel = wheelToRevealSection(viewport: observedGridRect, section: observedSectionRect, heading: observedHeadingRect,
                                           assets: [observedAssetRect], count: 1) else { throw Failure("actual clipped asset has no scroll plan") }
    try check(observedAssetRect.intersection(observedGridRect).contains(wheel.point) && wheel.pixels == -99,
              "one 99-pixel downward wheel is aimed inside the actually visible part of the single photo")
    try check(wheelToRevealSection(viewport: observedGridRect, section: observedSectionRect, heading: observedHeadingRect,
                                  assets: [observedAssetRect], count: 2) == nil, "incomplete count has no scroll plan")
    try check(wheelToRevealSection(viewport: observedGridRect, section: observedSectionRect.offsetBy(dx: 0, dy: -100),
                                  heading: observedHeadingRect.offsetBy(dx: 0, dy: -100),
                                  assets: [observedAssetRect.offsetBy(dx: 0, dy: -100)], count: 1) == nil,
              "fully visible batch never gets a wheel event")
    let photosWindow = WheelWindow(pid: 123, number: 8)
    func fakeWindow(_ owner: Int32, _ number: UInt32, rect: CGRect, alpha: Double = 1) -> [String: Any] {
        [kCGWindowOwnerPID as String: owner, kCGWindowNumber as String: number,
         kCGWindowBounds as String: rect.dictionaryRepresentation, kCGWindowAlpha as String: alpha]
    }
    let realGridWindow = fakeWindow(123, 8, rect: observedGridRect)
    let overlay = fakeWindow(456, 27, rect: observedGridRect)
    try check(windowCovering(wheel.point, windows: [overlay, realGridWindow])?.pid == 456,
              "an overlapping foreign window prevents targeting Photos")
    try check(windowCovering(wheel.point, windows: [[:], realGridWindow]) == nil,
              "window metadata gaps cannot silently hide an external overlay")
    try check(windowCovering(wheel.point, windows: [fakeWindow(456, 27, rect: observedGridRect, alpha: 0), realGridWindow]) == photosWindow,
              "transparent window ahead of the verified Photos window is ignored")
    let anchors = wheelCandidates(wheel, viewport: observedGridRect)
    let dockStrip = fakeWindow(1645, 51, rect: CGRect(x: 0, y: 825, width: 1512, height: 157))
    try check(anchors.count == 6 && anchors.first?.point == wheel.point &&
              anchors.allSatisfy { observedGridRect.contains($0.point) && $0.pixels == wheel.pixels },
              "candidate hit tests stay within the same grid and preserve the single intended scroll")
    try check(anchors.first(where: { windowCovering($0.point, windows: [dockStrip, realGridWindow]) == photosWindow })?.point == anchors[1].point,
              "a dock over the actual tile can be avoided with the grid center")
    try check(!anchors.contains { windowCovering($0.point, windows: [overlay, realGridWindow]) == photosWindow },
              "a full-screen external overlay blocks all candidate points")
    try check(singleTileRow(viewport: observedGridRect, section: observedSectionRect, heading: observedHeadingRect,
                            assets: [observedAssetRect], count: 1), "actual one-item section fits exactly one full-width visible row top")
    try check(!singleTileRow(viewport: observedGridRect, section: observedSectionRect, heading: observedHeadingRect,
                             assets: [observedAssetRect], count: 75), "one-row proof is unavailable for a multi-photo request")
    try check(!singleTileRow(viewport: observedGridRect, section: observedSectionRect, heading: observedHeadingRect,
                             assets: [observedAssetRect, observedAssetRect], count: 1), "a second child disallows one-photo proof")
    try check(!singleTileRow(viewport: observedGridRect, section: observedSectionRect.insetBy(dx: 0, dy: -7), heading: observedHeadingRect,
                             assets: [observedAssetRect], count: 1), "a section that extends below the tile is not proven")
    try check(!singleTileRow(viewport: observedGridRect, section: observedSectionRect, heading: observedHeadingRect,
                             assets: [observedAssetRect.offsetBy(dx: 80, dy: 0)], count: 1), "hidden columns cannot be inferred from a middle tile")
    try check(!singleTileRow(viewport: observedGridRect.insetBy(dx: 0, dy: 40), section: observedSectionRect, heading: observedHeadingRect,
                             assets: [observedAssetRect], count: 1), "a sliver of the row cannot certify one photo")
    let isolatedWheel = try gridWheelEvent(wheel, window: photosWindow) // Construct only; never posted.
    try check(isolatedWheel.type == .scrollWheel && isolatedWheel.location == wheel.point &&
              isolatedWheel.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == Int64(wheel.pixels) &&
              isolatedWheel.getIntegerValueField(.scrollWheelEventIsContinuous) != 0, "Quartz event is pixel scroll only at the verified point")
    try check(isolatedWheel.getIntegerValueField(.eventTargetUnixProcessID) == Int64(photosWindow.pid) &&
              isolatedWheel.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 0 && isolatedWheel.flags.isEmpty,
              "isolated wheel targets the verified process without horizontal input or modifiers")
    var stableSection = StableBatchReads<Int>()
    try check(!stableSection.record(header: newSingle, source: "group", assets: [1]), "one group sample is insufficient")
    try check(!stableSection.record(header: newSingle, source: "group", assets: [1]), "two group samples are insufficient")
    try check(!stableSection.record(header: nil, source: "group", assets: []), "preview/progress/unreadable sample resets the count")
    try check(!stableSection.record(header: newSingle, source: "group", assets: [1]), "a new streak starts after missing evidence")
    try check(!stableSection.record(header: newSingle, source: "group", assets: [2]), "changed native item identity resets the streak")
    try check(!stableSection.record(header: newSingle, source: "group", assets: [2]), "replacement item must be stable itself")
    try check(stableSection.record(header: newSingle, source: "group", assets: [2]), "three consecutive complete samples confirm the group")
    let fullText = "导入于2026年11月2日 22:13 159个项目"
    let viewportText = "导入于2026年11月2日 22:13 20个项目"
    let navHeading = SortNode(id: fullText, role: "AXHeading", token: 60)
    let navText = SortNode(id: fullText, role: kAXStaticTextRole, token: 61)
    let batchNavigation = SortNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole, token: 62, children: [navHeading, navText])
    let viewportHeader = SortNode(id: viewportText, role: kAXButtonRole, token: 63)
    func batchTitle(_ elements: [SortNode]) throws -> BatchHeader? {
        try scopedNavigationBatchHeader(elements, children: { $0.children }, identifier: { $0.id }, role: { $0.role }, labels: { [$0.id] })
    }
    let fullBatch = try batchTitle([batchNavigation, viewportHeader])
    try check(fullBatch?.count == 159 && fullBatch?.text == fullText, "navigation total 159 overrides virtual section 20")
    try check(fullBatch != nil && freshHeader(fullBatch!, fence: fullBatch!.date, submitted: fullBatch!.date,
                                            now: fullBatch!.date.addingTimeInterval(20), count: 159, before: []), "full navigation batch confirms requested 159")
    try check(!freshHeader(fullBatch!, fence: fullBatch!.date, submitted: fullBatch!.date,
                           now: fullBatch!.date.addingTimeInterval(20), count: 159, before: [fullText]), "navigation baseline cannot become new batch")
    let sectionOnly = try batchTitle([viewportHeader])
    try check(sectionOnly == nil, "viewport section cannot establish batch total without navigation")
    let fakeNavigation = SortNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole, token: 64, children: [viewportHeader])
    let buttonOnly = try batchTitle([fakeNavigation])
    try check(buttonOnly == nil, "navigation parsing excludes grid-style button roles")
    var ambiguousNavigation = false
    do { _ = try batchTitle([batchNavigation, batchNavigation]) } catch { ambiguousNavigation = true }
    try check(ambiguousNavigation, "duplicate navigation containers rejected")
    let conflictingText = SortNode(id: viewportText, role: kAXStaticTextRole, token: 65)
    var conflictingNavigation = false
    do { _ = try batchTitle([SortNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole, token: 66, children: [navText, conflictingText])]) }
    catch { conflictingNavigation = true }
    try check(conflictingNavigation, "conflicting full navigation totals rejected")
    // Shape and labels copied from the read-only 0.6.1 dump for request
    // 1274b2be-9e30-4f82-b283-4d1a144c212e: nav AXGroup -> AXCell -> two texts.
    struct NavigationDumpNode {
        let id: String
        let role: String
        let labels: [String]
        var children: [NavigationDumpNode] = []
    }
    func dumpBatchTitle(_ nodes: [NavigationDumpNode]) throws -> BatchHeader? {
        try scopedNavigationBatchHeader(nodes, children: { $0.children }, identifier: { $0.id },
                                         role: { $0.role }, labels: { $0.labels })
    }
    let observedFull = "导入于2026年11月3日 02:47 163个项目"
    let observedViewport = "导入于2026年11月3日 02:47 10个项目"
    let dateFragment = NavigationDumpNode(id: "", role: kAXStaticTextRole, labels: ["", "", "导入于2026年11月3日 02:47", ""])
    let countFragment = NavigationDumpNode(id: "", role: kAXStaticTextRole, labels: ["", "", "163个项目", ""])
    let observedCell = NavigationDumpNode(id: "", role: kAXCellRole, labels: ["", observedFull, "", ""], children: [dateFragment, countFragment])
    let observedNavigation = NavigationDumpNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole,
                                               labels: ["", "导航", "", ""], children: [observedCell])
    let gridCell = NavigationDumpNode(id: "mediaKind_asset_fixture", role: kAXCellRole, labels: [observedViewport])
    let observedGrid = NavigationDumpNode(id: "photos_collection_view", role: "AXCollection", labels: [], children: [gridCell])
    let observedHeader = try dumpBatchTitle([observedNavigation, observedGrid, observedCell, gridCell, dateFragment, countFragment])
    try check(observedHeader?.text == observedFull && observedHeader?.count == 163,
              "actual direct navigation AXCell description proves 163 despite virtual grid 10")
    let gridOnly = try dumpBatchTitle([observedGrid, gridCell, observedCell])
    try check(gridOnly == nil, "full AXCell labels outside exact navigation never establish batch total")
    let emptyNavigation = NavigationDumpNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole, labels: [], children: [])
    let outsideCell = try dumpBatchTitle([emptyNavigation, observedCell, observedGrid, gridCell])
    try check(outsideCell == nil, "flattened outside grid cells are not treated as navigation children")
    let groupWrappedCell = NavigationDumpNode(id: "", role: kAXGroupRole, labels: [], children: [observedCell])
    let nestedCell = try dumpBatchTitle([NavigationDumpNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole,
                                                          labels: [], children: [groupWrappedCell]), observedCell])
    try check(nestedCell == nil, "only immediate navigation children are eligible, not nested cell descendants")
    let fragmentCell = NavigationDumpNode(id: "", role: kAXCellRole, labels: ["", "", "", ""], children: [dateFragment, countFragment])
    let splitCell = try dumpBatchTitle([NavigationDumpNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole,
                                                         labels: [], children: [fragmentCell]), dateFragment, countFragment])
    try check(splitCell == nil, "date and count text children are never concatenated into a header")
    let splitLabels = NavigationDumpNode(id: "", role: kAXCellRole, labels: ["导入于2026年11月3日 02:47", "163个项目"])
    let fragments = try dumpBatchTitle([NavigationDumpNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole,
                                                         labels: [], children: [splitLabels, dateFragment, countFragment])])
    try check(fragments == nil, "separate labels and sibling texts cannot fabricate a complete header")
    let wrongNavigation = try dumpBatchTitle([NavigationDumpNode(id: "UXNavigationControllerSubtoolbarBackup", role: kAXGroupRole,
                                                                labels: [], children: [observedCell])])
    try check(wrongNavigation == nil, "navigation identifier must match exactly")
    var conflictingCellLabels = false
    let conflictedCell = NavigationDumpNode(id: "", role: kAXCellRole, labels: [observedFull, observedViewport])
    do { _ = try dumpBatchTitle([NavigationDumpNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole,
                                                  labels: [], children: [conflictedCell])]) }
    catch { conflictingCellLabels = true }
    try check(conflictingCellLabels, "conflicting complete labels on one navigation cell are rejected")
    var conflictingCellAndText = false
    let wrongText = NavigationDumpNode(id: "", role: kAXStaticTextRole, labels: [observedViewport])
    do { _ = try dumpBatchTitle([NavigationDumpNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole,
                                                  labels: [], children: [observedCell, wrongText])]) }
    catch { conflictingCellAndText = true }
    try check(conflictingCellAndText, "navigation cell and static text must agree on the complete batch")
    let duplicateLabelCell = NavigationDumpNode(id: "", role: kAXCellRole, labels: [observedFull, observedFull])
    let sameHeader = try dumpBatchTitle([NavigationDumpNode(id: "UXNavigationControllerSubtoolbar", role: kAXGroupRole,
                                                         labels: [], children: [duplicateLabelCell, observedCell])])
    try check(sameHeader?.count == 163, "identical full labels are one consistent header, not summed counts")
    try check(!shouldLocateLatestBatch(previewGone: true, freshNavigation: true, hasProgress: false, alreadyLocated: false), "confirmed navigation does not send End")
    try check(shouldLocateLatestBatch(previewGone: true, freshNavigation: false, hasProgress: false, alreadyLocated: false), "one initial positioning is allowed")
    try check(!shouldLocateLatestBatch(previewGone: true, freshNavigation: false, hasProgress: false, alreadyLocated: true), "positioning is never repeatedly sent")
    try check(!shouldLocateLatestBatch(previewGone: true, freshNavigation: false, hasProgress: true, alreadyLocated: false), "active import progress is not interrupted by End")
    try check(destinationLabelsAllowed(["photos-import", "添加至："], stagingName: "photos-import"), "split destination")
    try check(destinationLabelsAllowed(["photos-import 添加至："], stagingName: "photos-import"), "joined destination")
    try check(!destinationLabelsAllowed(["other", "添加至："], stagingName: "photos-import"), "wrong stage rejected")
    try check(parsePhotoDate("2026年10月31日21:13:11")?.0 == 20261031211311, "date seconds")
    try check(parsePhotoDate("2026年10月31日21:13")?.1 == true, "date minute")
    let a = PhotoRow(timeKey: 20261031211311, minutePrecision: false, sourceIndex: 1, x: 0, y: 0)
    let b = PhotoRow(timeKey: 20261031211312, minutePrecision: false, sourceIndex: 2, x: 100, y: 0)
    try check(verifyOrder([b, a], count: 2).0, "position determines order")
    try check(!verifyOrder([a], count: 2).0, "partial count rejected")
    let partial159 = verifyOrder(Array(repeating: a, count: 22), count: 159)
    try check(!partial159.0 && partial159.1.contains("22/159"), "full batch count does not imply full order from 22 readable assets")
    let tie = PhotoRow(timeKey: a.timeKey, minutePrecision: false, sourceIndex: 0, x: 100, y: 0)
    try check(!verifyOrder([a, tie], count: 2).0, "unknown tie rejected")
    let knownTie = PhotoRow(timeKey: a.timeKey, minutePrecision: false, sourceIndex: 2, x: 100, y: 0)
    try check(verifyOrder([a, knownTie], count: 2).0, "known tie accepted")
    let backwards = PhotoRow(timeKey: a.timeKey - 1, minutePrecision: false, sourceIndex: 2, x: 100, y: 0)
    try check(!verifyOrder([a, backwards], count: 2).0, "backward date rejected")
    try check(!verifyOrder([a, a], count: 2).0, "duplicate position rejected")
    try check(sourceIndex(["000002_test.heic"], names: ["000001_a.heic", "000002_test.heic"]) == 2, "source index")
    try check(failureText("failure", submitted: false).hasPrefix("PHOTO_FINISH_NOT_SUBMITTED："), "failure before sole submit")
    try check(failureText("failure", submitted: true).hasPrefix("PHOTO_FINISH_SUBMITTED_UNVERIFIED："), "failure after uncertain submit")
    print("PASS: \(passed) pure checks; no Photos, AX, permissions or import invoked")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let runner: Runner
    init(_ runner: Runner) { self.runner = runner }
    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.global(qos: .userInitiated).async {
            var status: Int32 = 0
            do { try self.runner.run() }
            catch is ReplayDetected {
                status = 1
                fputs("此导入请求已启动过；禁止重放，已有结果保持不变\n", stderr)
            }
            catch {
                status = 1
                try? self.runner.result(ok: false, error: failureText(error.localizedDescription, submitted: self.runner.submitted))
            }
            let finalStatus = status
            DispatchQueue.main.async { exit(finalStatus) }
        }
    }
}

do {
    if CommandLine.arguments == [CommandLine.arguments[0], "--self-test"] { try selfTest(); exit(0) }
    guard CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--request", CommandLine.arguments[2].hasPrefix("/") else { throw Failure("Usage: PhotoFinishPhotosHelper --request /absolute/request.json") }
    let requestURL = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
    let attributes = try requestURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
    guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw Failure("请求文件不是普通文件") }
    let data = try Data(contentsOf: requestURL)
    guard data.count <= 64 * 1024 else { throw Failure("请求文件过大") }
    let request = try JSONDecoder().decode(Request.self, from: data)
    let runner = try Runner(request, requestURL: requestURL)
    // This independent timer does not touch Runner state or compete with its
    // atomic receipt writes. Even a stuck AX call cannot outlive the bridge's
    // 720-second wait. Its prior durable attempt/pending receipt prevents retry.
    let watchdog = DispatchQueue(label: "com.photofinish.NativePhotosHelper.watchdog", qos: .userInitiated)
    watchdog.asyncAfter(deadline: .now() + 690) { Darwin._exit(124) }
    let app = NSApplication.shared
    let delegate = AppDelegate(runner)
    app.delegate = delegate
    app.setActivationPolicy(.prohibited)
    app.run()
} catch {
    fputs(error.localizedDescription + "\n", stderr)
    exit(2)
}
