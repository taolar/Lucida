import Foundation
import Darwin

/// 100% 纯 Swift 值类型 XML 节点（替代存在 macOS 27.2 释放缺陷的 NSXMLDocument/XMLElement）
public struct XmpNode: Sendable {
    public var name: String
    public var attributes: [(key: String, value: String)]
    public var children: [XmpNode]
    public var text: String

    public init(name: String, attributes: [(key: String, value: String)] = [], children: [XmpNode] = [], text: String = "") {
        self.name = name
        self.attributes = attributes
        self.children = children
        self.text = text
    }

    public var prefixName: String {
        guard let colon = name.firstIndex(of: ":") else { return "" }
        return String(name[..<colon])
    }

    public var localName: String {
        guard let colon = name.firstIndex(of: ":") else { return name }
        return String(name[name.index(after: colon)...])
    }

    public func attrValue(_ key: String) -> String? {
        attributes.first(where: { $0.key == key })?.value
    }

    public mutating func setAttr(_ key: String, _ value: String) {
        if let idx = attributes.firstIndex(where: { $0.key == key }) {
            attributes[idx].value = value
        } else {
            attributes.append((key: key, value: value))
        }
    }

    public mutating func removeAttr(where predicate: (String) -> Bool) {
        attributes.removeAll(where: { predicate($0.key) })
    }

    public func getProp(prefix: String, localName: String) -> String? {
        let qname = "\(prefix):\(localName)"
        if let val = attrValue(qname), !val.isEmpty {
            return val
        }
        for child in children where child.name == qname && child.children.isEmpty {
            let trimmed = child.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return nil
    }

    public mutating func removeProp(prefix: String, localName: String) {
        let qname = "\(prefix):\(localName)"
        attributes.removeAll(where: { $0.key == qname })
        children.removeAll(where: { $0.name == qname })
    }

    public mutating func setScalarProp(prefix: String, localName: String, value: String) {
        removeProp(prefix: prefix, localName: localName)
        setAttr("\(prefix):\(localName)", value)
    }

    private static func escapeAttr(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "\n": out += "&#xA;"
            case "\r": out += "&#xD;"
            default: out.append(ch)
            }
        }
        return out
    }

    private static func escapeText(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for ch in s {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            default: out.append(ch)
            }
        }
        return out
    }

    public func serialize() -> String {
        var out = "<\(name)"
        for (k, v) in attributes {
            out += " \(k)=\"\(Self.escapeAttr(v))\""
        }
        if children.isEmpty {
            if text.isEmpty {
                out += "/>"
            } else {
                out += ">\(Self.escapeText(text))</\(name)>"
            }
            return out
        }
        out += ">"
        for child in children {
            out += child.serialize()
        }
        out += "</\(name)>"
        return out
    }
}

private final class PureXmpParser: NSObject, XMLParserDelegate {
    private var stack: [XmpNode] = []
    private var root: XmpNode?
    private var parseError: Error?

    static func parse(_ data: Data) throws -> XmpNode {
        let delegate = PureXmpParser()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.shouldReportNamespacePrefixes = false
        parser.delegate = delegate
        guard parser.parse(), let root = delegate.root else {
            let reason = delegate.parseError?.localizedDescription ?? parser.parserError?.localizedDescription ?? "无效 XMP XML"
            throw LucidaError("解析 XMP 失败：\(reason)")
        }
        return root
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let sortedAttrs = attributeDict.sorted { a, b in
            let aNs = a.key.hasPrefix("xmlns") || a.key == "rdf:about"
            let bNs = b.key.hasPrefix("xmlns") || b.key == "rdf:about"
            if aNs != bNs { return aNs }
            return a.key < b.key
        }.map { (key: $0.key, value: $0.value) }
        stack.append(XmpNode(name: elementName, attributes: sortedAttrs))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard !stack.isEmpty else { return }
        stack[stack.count - 1].text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        guard let finished = stack.popLast() else { return }
        if stack.isEmpty {
            root = finished
        } else {
            stack[stack.count - 1].children.append(finished)
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) {
        self.parseError = parseError
    }
}

/// 处理 PureRAW DNG 的 XMP 调色嫁接、.acr AI 蒙版头部适配与原厂 .dcp 色彩表嵌入
public enum DngAdapter {
    public static let crsNS = "http://ns.adobe.com/camera-raw-settings/1.0/"
    public static let auxNS = "http://ns.adobe.com/exif/1.0/aux/"
    public static let tiffNS = "http://ns.adobe.com/tiff/1.0/"
    public static let rdfNS = "http://www.w3.org/1999/02/22-rdf-syntax-ns#"

    public static let dropCrsProps: Set<String> = ["Denoise", "RawDenoise", "AllowFilters"]
    public static let acrBinaryTags: Set<String> = [
        "MaskDigest", "BaseRawDepthTable", "BaseHighlightGuideTable",
        "BaseLayeredDepthTable", "OriginalInstanceDigest"
    ]

    private static let hex32Regex = try! NSRegularExpression(pattern: #"^[0-9A-Fa-f]{32}$"#)

    /// APFS 零拷贝克隆（跨文件系统自动降级为 copyItem）
    public static func cloneAPFS(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) {
            try fm.removeItem(at: dst)
        }
        let rc = src.path.withCString { sPtr in
            dst.path.withCString { dPtr in
                clonefile(sPtr, dPtr, 0)
            }
        }
        if rc != 0 {
            try fm.copyItem(at: src, to: dst)
        }
    }

    /// 查找大小写兼容的侧车文件（.xmp / .acr）
    public static func sidecar(for raw: URL, ext: String) -> URL? {
        let fm = FileManager.default
        let base = raw.deletingPathExtension()
        for suffix in [ext.lowercased(), ext.uppercased()] {
            let candidate = URL(fileURLWithPath: base.path + suffix)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let parent = raw.deletingLastPathComponent()
        let target = (base.lastPathComponent + ext).lowercased()
        if let items = try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            if let hit = items.first(where: { $0.lastPathComponent.lowercased() == target }) {
                return hit
            }
        }
        return nil
    }

    /// 将 Adobe .acr 二进制侧车第 8..11 字节扩展名改写为目标格式（如 DNG\0）
    public static func adaptAcrHeader(_ data: Data, ext: String = "DNG") -> Data {
        guard data.count >= 20, data[0] == 0x41, data[1] == 0x43, data[2] == 0x52, data[3] == 0x00 else {
            return data
        }
        let cleaned = ext.trimmingCharacters(in: CharacterSet(charactersIn: ".")).uppercased()
        var tagBytes = Array(cleaned.utf8.prefix(4))
        while tagBytes.count < 4 { tagBytes.append(0) }
        var out = data
        for i in 0..<4 {
            out[8 + i] = tagBytes[i]
        }
        return out
    }

    /// 解析 .acr 头部包含的全部 16 字节 MD5 表摘要
    public static func parseAcrDigests(_ data: Data) throws -> Set<String> {
        guard data.count >= 20, data[0] == 0x41, data[1] == 0x43, data[2] == 0x52, data[3] == 0x00 else {
            return []
        }
        let count = data.subdata(in: 12..<16).withUnsafeBytes { $0.load(as: UInt32.self).littleEndian }
        let tableEnd = 20 + Int(count) * 32
        guard tableEnd <= data.count else {
            throw LucidaError(".acr 侧车文件头损坏或被截断（期望 \(tableEnd) 字节，实际 \(data.count) 字节）")
        }
        var digests = Set<String>()
        for i in 0..<Int(count) {
            let start = 20 + i * 32
            let slice = data.subdata(in: start..<(start + 16))
            digests.insert(slice.map { String(format: "%02X", $0) }.joined())
        }
        return digests
    }

    /// 提取 XMP 中引用的全部 5 类二进制表摘要（纯 Swift XMLParser，零 NSXMLDocument）
    public static func requiredAcrDigests(in xmpURL: URL?) throws -> Set<String> {
        guard let xmpURL, FileManager.default.fileExists(atPath: xmpURL.path) else { return [] }
        let data = try Data(contentsOf: xmpURL)
        let root = try PureXmpParser.parse(data)
        var needed = Set<String>()
        func visit(_ node: XmpNode) {
            for (k, v) in node.attributes {
                let local = k.split(separator: ":").last.map(String.init) ?? k
                let trimmed = v.trimmingCharacters(in: .whitespacesAndNewlines)
                if acrBinaryTags.contains(local), isHex32(trimmed) {
                    needed.insert(trimmed.uppercased())
                }
            }
            if acrBinaryTags.contains(node.localName) {
                let trimmed = node.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if isHex32(trimmed) {
                    needed.insert(trimmed.uppercased())
                }
            }
            for child in node.children { visit(child) }
        }
        visit(root)
        return needed
    }

    private static func isHex32(_ s: String) -> Bool {
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        return hex32Regex.firstMatch(in: s, range: range) != nil
    }

    /// 强校验 .acr 覆盖 XMP 引用的全部 AI 蒙版/景深表
    public static func verifyAcrCoversXmp(xmpURL: URL?, acrURL: URL?, label: String) throws -> Data? {
        let acrData = acrURL.flatMap { try? Data(contentsOf: $0) }
        let needed = try requiredAcrDigests(in: xmpURL)
        if !needed.isEmpty {
            guard let data = acrData else {
                throw LucidaError("照片 \(label) 含有 AI 蒙版/镜头模糊/生成式移除，但缺少对应的 .acr 侧车文件。")
            }
            let available = try parseAcrDigests(data)
            let missing = needed.subtracting(available)
            if !missing.isEmpty {
                throw LucidaError("照片 \(label) 的 .acr 侧车缺少 \(missing.count) 项蒙版/景深数据表，请在 Lightroom 按 ⌘S 保存元数据后重试。")
            }
        }
        return acrData
    }

    /// 将源 .acr 适配 DNG\0 后同步至目标 DNG 旁
    @discardableResult
    public static func syncAcr(from rawOrAcr: URL, toDng dngURL: URL) throws -> URL? {
        let srcAcr: URL?
        if rawOrAcr.pathExtension.lowercased() == "acr" && FileManager.default.fileExists(atPath: rawOrAcr.path) {
            srcAcr = rawOrAcr
        } else {
            srcAcr = sidecar(for: rawOrAcr, ext: ".acr")
        }
        guard let src = srcAcr else { return nil }
        let adapted = adaptAcrHeader(try Data(contentsOf: src), ext: dngURL.pathExtension.isEmpty ? "DNG" : dngURL.pathExtension)
        let target = dngURL.deletingPathExtension().appendingPathExtension("acr")
        if let existing = try? Data(contentsOf: target), existing == adapted {
            return target
        }
        try adapted.write(to: target, options: .atomic)
        return target
    }

    // MARK: - 纯 Swift XMP 合并与 TIFF IFD0 Tag 700 更新

    private static func collectDescriptions(_ node: XmpNode) -> [XmpNode] {
        var out: [XmpNode] = []
        if node.name == "rdf:Description" || node.localName == "Description" {
            out.append(node)
        }
        for c in node.children { out.append(contentsOf: collectDescriptions(c)) }
        return out
    }

    private static func topLevelRdfDescriptions(_ node: XmpNode) -> [XmpNode] {
        if node.name == "rdf:RDF" || node.localName == "RDF" {
            return node.children.filter { $0.name == "rdf:Description" || $0.localName == "Description" }
        }
        var out: [XmpNode] = []
        for c in node.children { out.append(contentsOf: topLevelRdfDescriptions(c)) }
        return out
    }

    public static let lucidaNoOpticsMarker = "Lucida NoOptics"

    private static func hasLucidaNoOpticsMarker(in nodes: [XmpNode]) -> Bool {
        for n in nodes {
            if let tool = n.getProp(prefix: "xmp", localName: "CreatorTool"),
               tool.localizedCaseInsensitiveContains(lucidaNoOpticsMarker) {
                return true
            }
        }
        return false
    }

    private static func hasLensProp(in nodes: [XmpNode]) -> Bool {
        for n in nodes {
            if n.getProp(prefix: "aux", localName: "LensDistortInfo") != nil
                || n.getProp(prefix: "crs", localName: "LensProfileFilename") != nil {
                return true
            }
        }
        return false
    }

    private static func stripLrAiDenoiseFilters(from target: inout XmpNode) {
        for idx in stride(from: target.children.count - 1, through: 0, by: -1) {
            guard target.children[idx].name == "crs:FilterList" else { continue }
            var fl = target.children[idx]
            var remaining = 0
            for seqIdx in 0..<fl.children.count where fl.children[seqIdx].localName == "Seq" {
                var seq = fl.children[seqIdx]
                for liIdx in stride(from: seq.children.count - 1, through: 0, by: -1) {
                    let li = seq.children[liIdx]
                    guard li.localName == "li" else { continue }
                    let descs = li.children.filter { $0.localName == "Description" }
                    let candidates = descs.isEmpty ? [li] : descs
                    var isDenoise = false
                    for d in candidates {
                        let title = d.getProp(prefix: "crs", localName: "Title") ?? ""
                        let name = d.getProp(prefix: "crs", localName: "Name") ?? ""
                        if title.contains("Filter/Title/Denoise") || (name == "Enhance" && title.contains("Denoise")) {
                            isDenoise = true
                            break
                        }
                    }
                    if isDenoise {
                        seq.children.remove(at: liIdx)
                    } else {
                        remaining += 1
                    }
                }
                fl.children[seqIdx] = seq
            }
            if remaining == 0 {
                target.children.remove(at: idx)
            } else {
                target.children[idx] = fl
            }
        }
    }

    /// 合并原片 XMP 调色参数到 PureRAW DNG 的 XMP 负载中，同时返回该 DNG 是否检测到光学矫正
    public static func mergeXmpPayload(
        destBytes: Data,
        srcXmpURL: URL,
        dngName: String,
        forFusion: Bool = true
    ) throws -> (payload: Data, opticallyCorrected: Bool) {
        var trimmed = destBytes
        while trimmed.last == 0 { trimmed.removeLast() }
        let hadXpacket = String(data: trimmed.prefix(64), encoding: .utf8)?.contains("<?xpacket") == true

        var destRoot = try PureXmpParser.parse(trimmed)
        let srcRoot = try PureXmpParser.parse(try Data(contentsOf: srcXmpURL))

        let destDescsAll = collectDescriptions(destRoot)
        guard !destDescsAll.isEmpty else {
            throw LucidaError("DxO DNG 的 XMP 缺少 rdf:Description：\(dngName)")
        }
        let srcDescsAll = collectDescriptions(srcRoot)
        let isLucidaNoOptics = hasLucidaNoOpticsMarker(in: destDescsAll)
        let opticallyCorrected = !isLucidaNoOptics && hasLensProp(in: srcDescsAll) && !hasLensProp(in: destDescsAll)

        let topSrc = topLevelRdfDescriptions(srcRoot)
        let sources = topSrc.isEmpty ? srcDescsAll : topSrc

        // 清空目标树中所有 rdf:Description 节点上的原有 crs:* 属性和子元素
        func clearAllCrs(in node: inout XmpNode) {
            if node.name == "rdf:Description" || node.localName == "Description" {
                node.removeAttr(where: { $0.hasPrefix("crs:") })
                node.children.removeAll(where: { $0.name.hasPrefix("crs:") })
            }
            for i in 0..<node.children.count {
                clearAllCrs(in: &node.children[i])
            }
        }
        clearAllCrs(in: &destRoot)

        // 修改首个 rdf:Description（primary）
        func mutatePrimaryDescription(in node: inout XmpNode, body: (inout XmpNode) -> Void) -> Bool {
            if node.name == "rdf:Description" || node.localName == "Description" {
                body(&node)
                return true
            }
            for i in 0..<node.children.count {
                if mutatePrimaryDescription(in: &node.children[i], body: body) {
                    return true
                }
            }
            return false
        }

        let mutated = mutatePrimaryDescription(in: &destRoot) { primary in
            if primary.attrValue("xmlns:crs") == nil {
                primary.setAttr("xmlns:crs", crsNS)
            }
            if primary.attrValue("xmlns:tiff") == nil {
                primary.setAttr("xmlns:tiff", tiffNS)
            }

            for srcNode in sources {
                for (k, v) in srcNode.attributes where k.hasPrefix("crs:") {
                    let local = String(k.dropFirst(4))
                    primary.setScalarProp(prefix: "crs", localName: local, value: v)
                }
                for child in srcNode.children where child.name.hasPrefix("crs:") {
                    if child.children.isEmpty && child.attributes.isEmpty {
                        let txt = child.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        primary.setScalarProp(prefix: "crs", localName: child.localName, value: txt)
                    } else {
                        primary.children.append(child)
                    }
                }
            }

            for srcNode in sources {
                if let orient = srcNode.getProp(prefix: "tiff", localName: "Orientation") {
                    primary.setScalarProp(prefix: "tiff", localName: "Orientation", value: orient)
                    break
                }
            }

            // 仅替换 Lightroom 原生降噪（避免与 PureRAW DeepPRIME 重复降噪）；
            // 锐度（Sharpness）、曝光、色彩、曲线、蒙版与 HDREditMode 100% 忠于用户原片 .xmp 改动，绝不擅自增减
            primary.setScalarProp(prefix: "crs", localName: "LuminanceSmoothing", value: "0")
            primary.setScalarProp(prefix: "crs", localName: "ColorNoiseReduction", value: "0")
            for prop in dropCrsProps {
                primary.removeProp(prefix: "crs", localName: prop)
            }
            stripLrAiDenoiseFilters(from: &primary)

            if opticallyCorrected {
                primary.setScalarProp(prefix: "crs", localName: "LensProfileEnable", value: "0")
                primary.setScalarProp(prefix: "crs", localName: "LensProfileDistortionScale", value: "0")
                primary.setScalarProp(prefix: "crs", localName: "LensProfileVignettingScale", value: "0")
                primary.setScalarProp(prefix: "crs", localName: "AutoLateralCA", value: "0")
            }
            // DNG 容器必需标记：指示 Camera Raw 执行合并后的 XMP 参数而非跳过
            primary.setScalarProp(prefix: "crs", localName: "AlreadyApplied", value: "False")
            primary.setScalarProp(prefix: "crs", localName: "RawFileName", value: dngName)
        }
        guard mutated else {
            throw LucidaError("无法定位 DxO DNG 的主 rdf:Description：\(dngName)")
        }

        let xmlBody = destRoot.serialize()
        let finalStr: String
        if hadXpacket {
            finalStr = "<?xpacket begin=\"\u{FEFF}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n\(xmlBody)\n<?xpacket end=\"w\"?>"
        } else {
            finalStr = xmlBody
        }
        return (Data(finalStr.utf8), opticallyCorrected)
    }

    /// 原子更新 DNG 的 TIFF IFD0 Tag 700 (XMP)
    public static func attachXmp(
        toDng dngURL: URL,
        xmpURL: URL,
        rawFileName: String,
        forFusion: Bool = true
    ) throws -> Bool {
        let fh = try FileHandle(forUpdating: dngURL)
        defer { try? fh.close() }

        guard let header = try fh.read(upToCount: 8), header.count == 8 else {
            throw LucidaError("无法读取 DNG 头：\(dngURL.lastPathComponent)")
        }
        let littleEndian: Bool
        if header[0] == 0x49 && header[1] == 0x49 { littleEndian = true }
        else if header[0] == 0x4D && header[1] == 0x4D { littleEndian = false }
        else { throw LucidaError("不支持的 DNG 字节序：\(dngURL.lastPathComponent)") }

        func readU16(_ d: Data, _ o: Int) -> UInt16 {
            let v = d.subdata(in: o..<(o+2)).withUnsafeBytes { $0.load(as: UInt16.self) }
            return littleEndian ? v.littleEndian : v.bigEndian
        }
        func readU32(_ d: Data, _ o: Int) -> UInt32 {
            let v = d.subdata(in: o..<(o+4)).withUnsafeBytes { $0.load(as: UInt32.self) }
            return littleEndian ? v.littleEndian : v.bigEndian
        }
        func packU32(_ v: UInt32) -> Data {
            var val = littleEndian ? v.littleEndian : v.bigEndian
            return Data(bytes: &val, count: 4)
        }

        let version = readU16(header, 2)
        guard version == 42 else { throw LucidaError("无效 TIFF 版本：\(dngURL.lastPathComponent)") }
        let ifdOffset = UInt64(readU32(header, 4))

        try fh.seek(toOffset: ifdOffset)
        guard let cntData = try fh.read(upToCount: 2), cntData.count == 2 else {
            throw LucidaError("无法读取 IFD0 条目数")
        }
        let count = Int(readU16(cntData, 0))
        var foundLoc: UInt64?
        var xmpSize: Int = 0
        var xmpPtr: UInt64 = 0

        for i in 0..<count {
            let entryPos = ifdOffset + 2 + UInt64(i * 12)
            guard let entry = try fh.read(upToCount: 12), entry.count == 12 else { break }
            let tag = readU16(entry, 0)
            let kind = readU16(entry, 2)
            let size = readU32(entry, 4)
            let ptr = readU32(entry, 8)
            if tag == 700 && (kind == 1 || kind == 7) && size > 4 {
                foundLoc = entryPos + 4
                xmpSize = Int(size)
                xmpPtr = UInt64(ptr)
                break
            }
        }
        guard let loc = foundLoc else {
            throw LucidaError("DxO DNG 缺少 XMP 区块：\(dngURL.lastPathComponent)")
        }

        try fh.seek(toOffset: xmpPtr)
        guard let origXmp = try fh.read(upToCount: xmpSize), origXmp.count == xmpSize else {
            throw LucidaError("读取 DNG XMP 区块失败")
        }
        let (merged, opticallyCorrected) = try mergeXmpPayload(
            destBytes: origXmp,
            srcXmpURL: xmpURL,
            dngName: rawFileName,
            forFusion: forFusion
        )

        var eof = try fh.seekToEnd()
        if eof % 2 == 1 {
            try fh.write(contentsOf: Data([0]))
            eof += 1
        }
        guard eof + UInt64(merged.count) < UInt64(UInt32.max) else {
            throw LucidaError("DNG 超过 32 位 TIFF 偏移上限")
        }
        try fh.write(contentsOf: merged)
        try fh.seek(toOffset: loc)
        var patch = Data()
        patch.append(packU32(UInt32(merged.count)))
        patch.append(packU32(UInt32(eof)))
        try fh.write(contentsOf: patch)
        return opticallyCorrected
    }

    /// 查找匹配机型的 Adobe .dcp 色彩配置并嵌入落盘 DNG，使单独在 LR 打开 DNG 也不偏黄
    public static func findAdobeDCP(cameraModel: String, profileName: String = "Adobe Standard") -> URL? {
        let roots = [
            "/Library/Application Support/Adobe/CameraRaw/CameraProfiles",
            "/Applications/Adobe Lightroom Classic/Adobe Lightroom Classic.app/Contents/Resources/CameraProfiles"
        ]
        let cleanModel = cameraModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanModel.isEmpty else { return nil }
        let targetNames = [
            "\(cleanModel) \(profileName).dcp",
            "\(cleanModel) Adobe Standard.dcp"
        ]
        let fm = FileManager.default
        for root in roots where fm.fileExists(atPath: root) {
            let rootURL = URL(fileURLWithPath: root)
            if let enumerator = fm.enumerator(at: rootURL, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                for case let url as URL in enumerator where url.pathExtension.lowercased() == "dcp" {
                    let name = url.lastPathComponent
                    if targetNames.contains(where: { name.caseInsensitiveCompare($0) == .orderedSame }) {
                        return url
                    }
                }
            }
        }
        return nil
    }

    /// 标记由明室关闭 PureRAW 光学矫正生成的 DNG（保留 IFD0:ProfileName=Embedded 以便 ACR 自动加载完整外部原厂 .dcp）
    public static func markNoOpticalCorrections(inDng dngURL: URL, pool: ExifToolPool) {
        _ = try? pool.withWorker {
            try $0.execute([
                "-q", "-m", "-overwrite_original", "-P",
                "-XMP-xmp:CreatorTool=DxO PureRAW 6 (\(lucidaNoOpticsMarker))",
                dngURL.path
            ])
        }
    }

    public static func embedCameraDCP(intoDng dngURL: URL, pool: ExifToolPool) {
        guard let meta = try? pool.readTags(files: [dngURL], tags: ["IFD0:UniqueCameraModel", "XMP-crs:CameraProfile"]),
              let rec = meta[dngURL.path],
              let model = rec["IFD0:UniqueCameraModel"] as? String else { return }
        let prof = (rec["XMP-crs:CameraProfile"] as? String) ?? "Adobe Standard"
        guard let dcpURL = findAdobeDCP(cameraModel: model, profileName: prof) else { return }
        _ = try? pool.withWorker {
            try $0.execute([
                "-q", "-m", "-overwrite_original", "-P",
                "-TagsFromFile", dcpURL.path,
                "-ColorMatrix1", "-ColorMatrix2",
                "-CalibrationIlluminant1", "-CalibrationIlluminant2",
                "-ForwardMatrix1", "-ForwardMatrix2",
                "-ProfileToneCurve", "-ProfileCalibrationSig",
                dngURL.path
            ])
        }
    }

    /// 在临时目录中生成可供 Photoshop 渲染的 APFS 零拷贝 DNG + DNG\0 .acr 侧车
    public static func stageTempDng(
        dngURL: URL,
        sourceRaw: URL,
        xmpCarrier: URL?,
        scratchDir: URL,
        index: Int
    ) throws -> (stagedDng: URL, opticallyCorrected: Bool) {
        guard FileManager.default.fileExists(atPath: dngURL.path) else {
            throw LucidaError("找不到降噪 DNG：\(dngURL.path)")
        }
        let carrier = xmpCarrier ?? sourceRaw
        let xmp = sidecar(for: carrier, ext: ".xmp") ?? sidecar(for: sourceRaw, ext: ".xmp")
        let acr = sidecar(for: carrier, ext: ".acr") ?? sidecar(for: sourceRaw, ext: ".acr")
        let rawAcr = try verifyAcrCoversXmp(xmpURL: xmp, acrURL: acr, label: dngURL.lastPathComponent)

        if let acr {
            _ = try? syncAcr(from: acr, toDng: dngURL)
        }

        try FileManager.default.createDirectory(at: scratchDir, withIntermediateDirectories: true)
        let stagedDng = scratchDir.appendingPathComponent(String(format: "%04d_%@.dng", index, dngURL.deletingPathExtension().lastPathComponent))
        let stagedAcr = stagedDng.deletingPathExtension().appendingPathExtension("acr")
        try? FileManager.default.removeItem(at: stagedAcr)

        try cloneAPFS(from: dngURL, to: stagedDng)
        var opticallyCorrected = false
        if let xmp {
            opticallyCorrected = try attachXmp(toDng: stagedDng, xmpURL: xmp, rawFileName: dngURL.lastPathComponent, forFusion: true)
        }
        if let rawAcr {
            let adapted = adaptAcrHeader(rawAcr, ext: "DNG")
            try adapted.write(to: stagedAcr, options: .atomic)
        }
        return (stagedDng, opticallyCorrected)
    }
}
