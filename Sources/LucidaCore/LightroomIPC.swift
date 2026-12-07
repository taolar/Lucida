import Foundation
import Darwin

/// POSIX 原子 JSON 写入器（使用 rename 替代 replaceItemAt，目标不存在或已存在均 100% 原子生效）
public enum AtomicJSON {
    public static func write(_ obj: Any, to url: URL) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        let data = try JSONSerialization.data(withJSONObject: obj, options: [])
        try data.write(to: tmp)
        let rc = tmp.path.withCString { src in
            url.path.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        if rc != 0 {
            let errNo = errno
            try? FileManager.default.removeItem(at: tmp)
            throw LucidaError("原子写入 \(url.lastPathComponent) 失败（errno=\(errNo)）")
        }
    }
}

/// Lightroom Classic <-> Lucida.app 本地文件 RPC 桥接（含心跳保活、热切换会话与后台守护连接）
public final class LightroomIPC {
    public static var appSupportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Lucida", isDirectory: true)
    }

    public static var activeSessionPointerURL: URL {
        appSupportDir.appendingPathComponent("active-session.json")
    }

    public let sessionDir: URL
    private var heartbeatTimer: DispatchSourceTimer?

    public init(sessionDir: URL) {
        self.sessionDir = sessionDir
    }

    public static func loadSession(from dir: URL) throws -> LightroomSessionInfo {
        let url = dir.appendingPathComponent("session.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(LightroomSessionInfo.self, from: data)
    }

    /// 若 Lightroom Classic 后台 Init.lua 守护协程正在运行，主动向其申请建立实时会话
    public static func requestDaemonSession(timeout: TimeInterval = 2.5) -> URL? {
        let reqURL = appSupportDir.appendingPathComponent("lr-daemon-req.json")
        let respURL = appSupportDir.appendingPathComponent("lr-daemon-resp-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: respURL) }
        do {
            try AtomicJSON.write([
                "id": UUID().uuidString,
                "cmd": "create_session",
                "respPath": respURL.path,
            ], to: reqURL)
        } catch {
            return nil
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: respURL.path),
               let data = try? Data(contentsOf: respURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["ok"] as? Bool) == true,
               let dir = obj["sessionDir"] as? String {
                return URL(fileURLWithPath: dir)
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
        try? FileManager.default.removeItem(at: reqURL)
        return nil
    }

    private func writeHeartbeatOnce() {
        let hbURL = sessionDir.appendingPathComponent("app-heartbeat")
        let stamp = String(Int(Date().timeIntervalSince1970))
        try? stamp.write(to: hbURL, atomically: true, encoding: .utf8)
    }

    public func startHeartbeat() {
        stopHeartbeat()
        // 启动瞬间立即同步落盘一次心跳，避免看门狗误判
        writeHeartbeatOnce()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        timer.schedule(deadline: .now() + .seconds(2), repeating: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.writeHeartbeatOnce()
        }
        timer.resume()
        heartbeatTimer = timer
    }

    public func stopHeartbeat() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    /// 握手探测：确认 Lightroom 侧协程存活并返回编目与选片数
    public func requestPing(timeout: TimeInterval = 5) throws -> (catalogPath: String, selectedCount: Int) {
        let cmdID = UUID().uuidString
        let respURL = sessionDir.appendingPathComponent("lr-resp-\(cmdID).json")
        defer { try? FileManager.default.removeItem(at: respURL) }
        try AtomicJSON.write([
            "id": cmdID,
            "cmd": "ping",
            "respPath": respURL.path,
        ], to: sessionDir.appendingPathComponent("lr-cmd.json"))
        let obj = try waitForResponseObject(respURL, timeout: timeout)
        let cat = (obj["catalogPath"] as? String) ?? ""
        let cnt = (obj["selectedCount"] as? Int) ?? 0
        return (cat, cnt)
    }

    /// 实时刷新 Lightroom 当前选片
    public func requestRefreshSelection(timeout: TimeInterval = 15) throws -> LightroomSessionInfo {
        let cmdID = UUID().uuidString
        let respURL = sessionDir.appendingPathComponent("lr-resp-\(cmdID).json")
        defer { try? FileManager.default.removeItem(at: respURL) }
        try AtomicJSON.write([
            "id": cmdID,
            "cmd": "refresh_selection",
            "respPath": respURL.path,
        ], to: sessionDir.appendingPathComponent("lr-cmd.json"))
        let obj = try waitForResponseObject(respURL, timeout: timeout)
        if let sessObj = obj["session"],
           let sessData = try? JSONSerialization.data(withJSONObject: sessObj),
           let info = try? JSONDecoder().decode(LightroomSessionInfo.self, from: sessData) {
            return info
        }
        return try Self.loadSession(from: sessionDir)
    }

    /// 请求 Lightroom 回写 GPS 坐标到编目
    public func requestSetGPS(locations: [String: (lat: Double, lon: Double)]) throws {
        guard !locations.isEmpty else { return }
        var locDict: [String: [String: Double]] = [:]
        for (path, coord) in locations {
            locDict[path] = ["latitude": coord.lat, "longitude": coord.lon]
        }
        let cmdID = UUID().uuidString
        let respURL = sessionDir.appendingPathComponent("lr-resp-\(cmdID).json")
        defer { try? FileManager.default.removeItem(at: respURL) }
        try AtomicJSON.write([
            "id": cmdID,
            "cmd": "set_gps",
            "locations": locDict,
            "respPath": respURL.path,
        ], to: sessionDir.appendingPathComponent("lr-cmd.json"))
        _ = try waitForResponseObject(respURL, timeout: 90)
    }

    /// 请求 Lightroom 异步启动 4 路并发 ExportSession（降噪直出时可仅收集未落盘 XMP/ACR 载体）
    public func requestStartRender(
        photoPaths: [String],
        fromDng: Bool,
        colorSpace: OutputColorSpace,
        maxEdge: Int?,
        natReadyDir: URL,
        carriersOutPath: URL,
        carriersOnly: Bool = false
    ) throws -> URL {
        let cmdID = UUID().uuidString
        let respURL = sessionDir.appendingPathComponent("lr-resp-\(cmdID).json")
        var payload: [String: Any] = [
            "id": cmdID,
            "cmd": "render",
            "photoPaths": photoPaths,
            "fromDng": fromDng,
            "carriersOnly": carriersOnly,
            "colorSpace": colorSpace.rawValue,
            "natReadyDir": natReadyDir.path,
            "carriersPath": carriersOutPath.path,
            "respPath": respURL.path,
        ]
        if let edge = maxEdge { payload["maxEdge"] = edge }
        try AtomicJSON.write(payload, to: sessionDir.appendingPathComponent("lr-cmd.json"))
        return respURL
    }

    @discardableResult
    public func waitForResponseObject(_ respURL: URL, timeout: TimeInterval = 3600) throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        let fm = FileManager.default
        while Date() < deadline {
            if fm.fileExists(atPath: respURL.path),
               let data = try? Data(contentsOf: respURL),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if (obj["ok"] as? Bool) == true {
                    return obj
                }
                let errMsg = (obj["error"] as? String) ?? "Lightroom 执行指令失败"
                throw LucidaError(errMsg)
            }
            Thread.sleep(forTimeInterval: 0.08)
        }
        throw LucidaError("等待 Lightroom 响应超时，请确认 Lightroom 未被弹窗阻塞。")
    }

    public func waitForResponse(_ respURL: URL, timeout: TimeInterval = 3600) throws {
        _ = try waitForResponseObject(respURL, timeout: timeout)
    }

    public func sendCancel() {
        let cancelURL = sessionDir.appendingPathComponent("cancel")
        try? "1".write(to: cancelURL, atomically: true, encoding: .utf8)
    }

    public func sendClose() {
        try? AtomicJSON.write(["id": UUID().uuidString, "cmd": "close"], to: sessionDir.appendingPathComponent("lr-cmd.json"))
        stopHeartbeat()
    }
}
