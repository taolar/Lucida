import XCTest
import Foundation
import CoreGraphics
import ImageIO
import SQLite3
import UniformTypeIdentifiers
@testable import LucidaCore

final class LucidaCoreTests: XCTestCase {
    private var tmpDir: URL!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("LucidaTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testProjectResolverSupportsAllCameraFoldersAndFinalDefault() throws {
        let shoot = tmpDir.appendingPathComponent("20261129-测试场次", isDirectory: true)
        let r62 = shoot.appendingPathComponent("r62", isDirectory: true)
        let mini = shoot.appendingPathComponent("mini5pro", isDirectory: true)
        try FileManager.default.createDirectory(at: r62, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mini, withIntermediateDirectories: true)
        let gpx = shoot.appendingPathComponent("20261129.gpx")
        try "<gpx/>".write(to: gpx, atomically: true, encoding: .utf8)
        let cr3 = r62.appendingPathComponent("IMG_0001.CR3")
        try Data("raw".utf8).write(to: cr3)

        let ctx = ProjectResolver.resolve(from: cr3)
        XCTAssertEqual(ctx.shootName, "20261129-测试场次")
        XCTAssertEqual(ctx.cameraName, "r62")
        XCTAssertEqual(ctx.finalDir.lastPathComponent, "final")
        XCTAssertEqual(ctx.denoisedDir.lastPathComponent, "denoised")
        XCTAssertEqual(ctx.detectedGpx?.lastPathComponent, "20261129.gpx")

        // 老场次若只有 heic/ 没有 final/，只读兼容回退到 heic/
        let legacyHeic = r62.appendingPathComponent("heic", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyHeic, withIntermediateDirectories: true)
        XCTAssertEqual(ctx.existingDeliverableDir.lastPathComponent, "heic")

        // 一旦存在 final/ 则优先 final/
        try FileManager.default.createDirectory(at: ctx.finalDir, withIntermediateDirectories: true)
        XCTAssertEqual(ctx.existingDeliverableDir.lastPathComponent, "final")
    }

    func testAcrHeaderAdaptationAndDigestVerification() throws {
        // 构造合法 ACR\0 头部 + 1 个 16 字节 MD5 表项
        var header = Data([0x41, 0x43, 0x52, 0x00, 0x01, 0x00, 0x00, 0x00])
        header.append(contentsOf: [0x41, 0x52, 0x57, 0x00]) // ARW\0
        var count = UInt32(1).littleEndian
        header.append(Data(bytes: &count, count: 4))
        header.append(Data(repeating: 0, count: 4))
        // 16 字节 digest = 0123456789ABCDEF0123456789ABCDEF + 16 字节元数据
        let digestBytes: [UInt8] = [0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF]
        header.append(contentsOf: digestBytes)
        header.append(Data(repeating: 0, count: 16))

        let adapted = DngAdapter.adaptAcrHeader(header, ext: "DNG")
        XCTAssertEqual(String(data: adapted.subdata(in: 8..<11), encoding: .ascii), "DNG")
        XCTAssertEqual(adapted[11], 0)

        let digests = try DngAdapter.parseAcrDigests(adapted)
        XCTAssertTrue(digests.contains("0123456789ABCDEF0123456789ABCDEF"))

        let xmpURL = tmpDir.appendingPathComponent("sample.xmp")
        let xmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:MaskDigest="0123456789ABCDEF0123456789ABCDEF"/>
         </rdf:RDF>
        </x:xmpmeta>
        """
        try xmp.write(to: xmpURL, atomically: true, encoding: .utf8)
        let acrURL = tmpDir.appendingPathComponent("sample.acr")
        try header.write(to: acrURL)
        let verified = try DngAdapter.verifyAcrCoversXmp(xmpURL: xmpURL, acrURL: acrURL, label: "sample.dng")
        XCTAssertNotNil(verified)
    }

    func testXmpMergeHandlesExifToolElementFormAndPreservesOrientationAndLensProfile() throws {
        let dngXmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:aux="http://ns.adobe.com/exif/1.0/aux/"
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
            aux:LensDistortInfo="1035644136/1073741824 0 0 0"
            crs:Exposure2012="0.00"/>
         </rdf:RDF>
        </x:xmpmeta>
        """
        // 模拟 ExifTool 写入 GPS 后的子元素格式 XMP + LrC 16 FilterList AI Denoise
        let srcXmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:tiff="http://ns.adobe.com/tiff/1.0/"
            xmlns:aux="http://ns.adobe.com/exif/1.0/aux/"
            xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/">
            <tiff:Orientation>8</tiff:Orientation>
            <aux:LensDistortInfo>1035644136/1073741824 0 0 0</aux:LensDistortInfo>
            <crs:Exposure2012>+0.65</crs:Exposure2012>
            <crs:Sharpness>55</crs:Sharpness>
            <crs:LuminanceSmoothing>30</crs:LuminanceSmoothing>
            <crs:LensProfileEnable>1</crs:LensProfileEnable>
            <crs:FilterList>
             <rdf:Seq>
              <rdf:li crs:Name="Enhance" crs:Title="Filter/Title/Denoise"/>
             </rdf:Seq>
            </crs:FilterList>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let srcURL = tmpDir.appendingPathComponent("src.xmp")
        try srcXmp.write(to: srcURL, atomically: true, encoding: .utf8)

        let (merged, opticallyCorrected) = try DngAdapter.mergeXmpPayload(
            destBytes: Data(dngXmp.utf8), srcXmpURL: srcURL, dngName: "DSC02335_DeepPrimeXD3.dng"
        )
        XCTAssertFalse(opticallyCorrected)
        let text = String(data: merged, encoding: .utf8)!
        XCTAssertTrue(text.contains("tiff:Orientation=\"8\""))
        XCTAssertTrue(text.contains("crs:Sharpness=\"55\"")) // 100% 保留用户原值 55，绝不减 40
        XCTAssertTrue(text.contains("crs:LuminanceSmoothing=\"0\""))
        XCTAssertTrue(text.contains("crs:LensProfileEnable=\"1\""))
        XCTAssertFalse(text.contains("Filter/Title/Denoise"))
    }

    func testChronologicalInsertIndexForImportsFolder() {
        let existing = [
            "19961121-云南d1民族村滇池",
            "20261119-嘉禾路蓝海龟",
            "20261125-大嶝岛拍鸟无收获",
        ]
        // 最新场次插入末尾
        XCTAssertEqual(PhotosImporter.chronologicalInsertIndex(for: "20261129-SampleShoot", existingTitles: existing), 3)
        // 中间补导历史场次插入正序位置
        XCTAssertEqual(PhotosImporter.chronologicalInsertIndex(for: "20261122-测试插队", existingTitles: existing), 2)
    }

    func testChronologicalSortSubsecondsAndMixedVideoUTC() throws {
        // 1. 精确时间戳解析：前导零亚秒 (.008 < .080 < .391) 与视频 UTC vs +08:00 照片对齐
        let t1 = try XCTUnwrap(PhotosImporter.parseCaptureTimestamp("2026:11:29 14:27:59.008+08:00"))
        let t2 = try XCTUnwrap(PhotosImporter.parseCaptureTimestamp("2026:11:29 14:27:59.080+08:00"))
        let t3 = try XCTUnwrap(PhotosImporter.parseCaptureTimestamp("2026:11:29 14:27:59.391+08:00"))
        XCTAssertLessThan(t1, t2)
        XCTAssertLessThan(t2, t3)
        XCTAssertEqual(t2 - t1, 0.072, accuracy: 1e-6)
        XCTAssertEqual(t3 - t2, 0.311, accuracy: 1e-6)

        // 同一时刻：北京 16:00:00+08:00 照片 == UTC 08:00:00 QuickTime 视频
        let photoEpoch = try XCTUnwrap(PhotosImporter.parseCaptureTimestamp("2026:11:29 16:00:00+08:00"))
        let qtVideoEpoch = try XCTUnwrap(PhotosImporter.parseCaptureTimestamp("2026:11:29 08:00:00", assumeUTC: true))
        let keysVideoEpoch = try XCTUnwrap(PhotosImporter.parseCaptureTimestamp("2026:11:29 16:00:00+08:00"))
        XCTAssertEqual(photoEpoch, qtVideoEpoch, accuracy: 1e-6)
        XCTAssertEqual(photoEpoch, keysVideoEpoch, accuracy: 1e-6)

        // 2. 真实 ExifTool 写入三张含前导零亚秒连拍的测试 HEIC（文件名故意倒序）
        guard FileManager.default.isExecutableFile(atPath: ExifToolWorker.defaultExecutable) else { return }
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.2, 0.6, 0.4, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let img = ctx.makeImage()!

        let fLate = tmpDir.appendingPathComponent("A_late.heic")
        let fMid = tmpDir.appendingPathComponent("B_mid.heic")
        let fEarly = tmpDir.appendingPathComponent("C_early.heic")
        for f in [fLate, fMid, fEarly] {
            let dest = CGImageDestinationCreateWithURL(f as CFURL, UTType.heic.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, img, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
        }

        let pool = ExifToolPool(size: 2)
        defer { pool.closeAll() }
        _ = try pool.withWorker { try $0.execute(["-overwrite_original", "-DateTimeOriginal=2026:11:29 14:27:59", "-SubSecTimeOriginal=391", "-OffsetTimeOriginal=+08:00", fLate.path]) }
        _ = try pool.withWorker { try $0.execute(["-overwrite_original", "-DateTimeOriginal=2026:11:29 14:27:59", "-SubSecTimeOriginal=080", "-OffsetTimeOriginal=+08:00", fMid.path]) }
        _ = try pool.withWorker { try $0.execute(["-overwrite_original", "-DateTimeOriginal=2026:11:29 14:27:59", "-SubSecTimeOriginal=008", "-OffsetTimeOriginal=+08:00", fEarly.path]) }

        let sorted = PhotosImporter.sortChronologically([fLate, fMid, fEarly], exifPool: pool)
        XCTAssertEqual(sorted.map(\.lastPathComponent), ["C_early.heic", "B_mid.heic", "A_late.heic"])

        // 3. 可选本地真实场次只读排序验证（通过环境变量 LUCIDA_TEST_FINAL_DIR 指定）
        let realFinalDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LUCIDA_TEST_FINAL_DIR"] ?? "/nonexistent/sample/final", isDirectory: true)
        if FileManager.default.fileExists(atPath: realFinalDir.path) {
            let realFiles = ProjectResolver.scanDeliverables(in: realFinalDir, recursive: false).reversed()
            let infos = PhotosImporter.extractCaptureInfos(Array(realFiles), exifPool: pool)
            XCTAssertGreaterThanOrEqual(infos.count, 1)
            for i in 0..<max(0, infos.count - 1) {
                XCTAssertLessThanOrEqual(infos[i].utcEpoch, infos[i + 1].utcEpoch)
            }
        }
    }

    func testReorderByIdentifierPreservesTargetOrder() {
        struct MockAsset { let id: String }
        // 模拟 PHAsset.fetchAssets 按 Z_PK 乱序返回
        let fetched = [MockAsset(id: "UUID-3/L0/001"), MockAsset(id: "UUID-1/L0/001"), MockAsset(id: "UUID-2/L0/001")]
        let target = ["UUID-1/L0/001", "UUID-2/L0/001", "UUID-3/L0/001"]
        let reordered = PhotosImporter.reorderByIdentifier(fetched, orderedIDs: target, idOf: \.id)
        XCTAssertEqual(reordered.map(\.id), target)
    }

    func testPostImportOrderVerificationCatchesInversionsAndPassesValidSession() throws {
        // 构造最小兼容 Photos.sqlite 结构的合成测试库
        func makeSyntheticDB(name: String, statements: [String]) throws -> URL {
            let url = tmpDir.appendingPathComponent(name)
            var db: OpaquePointer?
            XCTAssertEqual(sqlite3_open(url.path, &db), SQLITE_OK)
            defer { sqlite3_close(db) }
            let schema = """
            CREATE TABLE ZGENERICALBUM (Z_PK INTEGER PRIMARY KEY, ZKIND INTEGER, ZTITLE TEXT, ZTRASHEDSTATE INTEGER, ZPARENTFOLDER INTEGER);
            CREATE TABLE ZADDITIONALASSETATTRIBUTES (Z_PK INTEGER PRIMARY KEY, ZORIGINALFILENAME TEXT, ZORIGINALFILESIZE INTEGER);
            CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZUUID TEXT, ZDATECREATED REAL, ZADDEDDATE REAL, ZWIDTH INTEGER, ZHEIGHT INTEGER, ZIMPORTSESSION INTEGER, ZTRASHEDSTATE INTEGER, ZADDITIONALATTRIBUTES INTEGER);
            CREATE TABLE Z_34ASSETS (Z_34ALBUMS INTEGER, Z_3ASSETS INTEGER, Z_FOK_3ASSETS INTEGER);
            """
            XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
            for sql in statements {
                XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK, "SQL failed: \(sql)")
            }
            return url
        }

        let baseEpoch = 1_764_397_600.0
        let expected: [PhotosImporter.CaptureInfo] = [
            .init(url: URL(fileURLWithPath: "/tmp/DSC0001.heic"), filename: "DSC0001.heic", fileSize: 1000, utcEpoch: baseEpoch + 10, isVideo: false, timeSource: "EXIF"),
            .init(url: URL(fileURLWithPath: "/tmp/DSC0002.heic"), filename: "DSC0002.heic", fileSize: 2000, utcEpoch: baseEpoch + 20, isVideo: false, timeSource: "EXIF"),
            .init(url: URL(fileURLWithPath: "/tmp/DSC0003.heic"), filename: "DSC0003.heic", fileSize: 3000, utcEpoch: baseEpoch + 30, isVideo: false, timeSource: "EXIF"),
        ]

        // 场景 1：ZADDEDDATE 严格递增、Z_PK 乱序（与苹果原生导入预览真实行为一致）-> 必须 100% 通过！
        let okDB = try makeSyntheticDB(name: "ok.sqlite", statements: [
            "INSERT INTO ZGENERICALBUM VALUES (10, 4000, 'imports', 0, NULL);",
            "INSERT INTO ZGENERICALBUM VALUES (100, 1506, NULL, 0, NULL);",
            "INSERT INTO ZGENERICALBUM VALUES (200, 2, '20261129-测试', 0, 10);",
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (1, 'DSC0001.heic', 1000);",
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (2, 'DSC0002.heic', 2000);",
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (3, 'DSC0003.heic', 3000);",
            // 注意 Z_PK 故意为 503, 501, 502（乱序），但 ZADDEDDATE 严格递增 100.001 < 100.006 < 100.011
            "INSERT INTO ZASSET VALUES (503, 'U1', \(baseEpoch + 10 - PhotosImporter.appleEpochOffset), 100.001, 4000, 3000, 100, 0, 1);",
            "INSERT INTO ZASSET VALUES (501, 'U2', \(baseEpoch + 20 - PhotosImporter.appleEpochOffset), 100.006, 4000, 3000, 100, 0, 2);",
            "INSERT INTO ZASSET VALUES (502, 'U3', \(baseEpoch + 30 - PhotosImporter.appleEpochOffset), 100.011, 4000, 3000, 100, 0, 3);",
            "INSERT INTO Z_34ASSETS VALUES (200, 503, 1024), (200, 501, 2048), (200, 502, 3072);",
        ])
        let okRes = try PhotosImporter.verifySessionOrderInDatabase(dbURL: okDB, baselineSessions: [:], expectedItems: expected)
        XCTAssertTrue(okRes.allOrdered)
        XCTAssertEqual(okRes.sessionInversions, 0)
        XCTAssertEqual(okRes.exactPositionalMatches, 3)
        let okAlb = try PhotosImporter.verifyAlbumOrderInDatabase(dbURL: okDB, albumTitle: "20261129-测试", expectedOrderedUUIDs: ["U1", "U2", "U3"])
        XCTAssertEqual(okAlb.found, 3)
        XCTAssertEqual(okAlb.inversions, 0)

        // 场景 2：ZADDEDDATE 出现倒序（DSC0003 抢跑排在 DSC0002 前面）-> 必须精准拦截报错！
        let invDB = try makeSyntheticDB(name: "inv.sqlite", statements: [
            "INSERT INTO ZGENERICALBUM VALUES (100, 1506, NULL, 0, NULL);",
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (1, 'DSC0001.heic', 1000);",
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (2, 'DSC0002.heic', 2000);",
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (3, 'DSC0003.heic', 3000);",
            "INSERT INTO ZASSET VALUES (501, 'U1', \(baseEpoch + 10 - PhotosImporter.appleEpochOffset), 100.001, 4000, 3000, 100, 0, 1);",
            "INSERT INTO ZASSET VALUES (502, 'U3', \(baseEpoch + 30 - PhotosImporter.appleEpochOffset), 100.005, 4000, 3000, 100, 0, 3);",
            "INSERT INTO ZASSET VALUES (503, 'U2', \(baseEpoch + 20 - PhotosImporter.appleEpochOffset), 100.009, 4000, 3000, 100, 0, 2);",
        ])
        let invRes = try PhotosImporter.verifySessionOrderInDatabase(dbURL: invDB, baselineSessions: [:], expectedItems: expected)
        XCTAssertFalse(invRes.allOrdered)
        XCTAssertEqual(invRes.sessionInversions, 1)

        // 场景 3：拆成 2 个独立 ZIMPORTSESSION -> 必须精准拦截！
        let splitDB = try makeSyntheticDB(name: "split.sqlite", statements: [
            "INSERT INTO ZGENERICALBUM VALUES (100, 1506, NULL, 0, NULL);",
            "INSERT INTO ZGENERICALBUM VALUES (101, 1506, NULL, 0, NULL);",
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (1, 'DSC0001.heic', 1000);",
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (2, 'DSC0002.heic', 2000);",
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (3, 'DSC0003.heic', 3000);",
            "INSERT INTO ZASSET VALUES (501, 'U1', \(baseEpoch + 10 - PhotosImporter.appleEpochOffset), 100.001, 4000, 3000, 100, 0, 1);",
            "INSERT INTO ZASSET VALUES (502, 'U2', \(baseEpoch + 20 - PhotosImporter.appleEpochOffset), 100.005, 4000, 3000, 100, 0, 2);",
            "INSERT INTO ZASSET VALUES (503, 'U3', \(baseEpoch + 30 - PhotosImporter.appleEpochOffset), 100.009, 4000, 3000, 101, 0, 3);",
        ])
        let splitRes = try PhotosImporter.verifySessionOrderInDatabase(dbURL: splitDB, baselineSessions: [:], expectedItems: expected)
        XCTAssertFalse(splitRes.allOrdered)

        // 场景 4：只读抽检本机真实 Photos.sqlite 历史正序批次 872 与 874
        if let realDB = try? PhotosImporter.activePhotosDatabase() {
            let rows872 = try PhotosImporter.fetchSessionAssets(dbURL: realDB, sessionPK: 872)
            if rows872.count >= 2 {
                for i in 0..<(rows872.count - 1) {
                    if let d1 = rows872[i].dateCreated, let d2 = rows872[i + 1].dateCreated {
                        XCTAssertLessThanOrEqual(d1, d2 + 1.0, "真实批次 872 ZADDEDDATE 顺序应非递减")
                    }
                }
            }
        }
    }

    func testInstanceIDRefreshPreservesMtimeAndVerifiesUniqueness() throws {
        guard FileManager.default.isExecutableFile(atPath: ExifToolWorker.defaultExecutable) else { return }
        // 生成两张最小合法 HEIC 测试文件
        let cs = CGColorSpace(name: CGColorSpace.displayP3)!
        let ctx = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(colorSpace: cs, components: [0.3, 0.5, 0.7, 1.0])!)
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        let img = ctx.makeImage()!

        let f1 = tmpDir.appendingPathComponent("test1.heic")
        let f2 = tmpDir.appendingPathComponent("test2.heic")
        for f in [f1, f2] {
            let dest = CGImageDestinationCreateWithURL(f as CFURL, UTType.heic.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, img, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
        }

        let pool = ExifToolPool(size: 2)
        defer { pool.closeAll() }

        // 先写入已知旧 InstanceID
        _ = try pool.withWorker { try $0.execute(["-overwrite_original", "-XMP-xmpMM:InstanceID=xmp.iid:old-1", f1.path]) }
        _ = try pool.withWorker { try $0.execute(["-overwrite_original", "-XMP-xmpMM:InstanceID=xmp.iid:old-2", f2.path]) }

        var stBefore = stat()
        XCTAssertEqual(stat(f1.path, &stBefore), 0)

        let res = try pool.refreshInstanceIDs(files: [f1, f2]) { _, _ in }
        XCTAssertEqual(res.refreshed, 2)
        XCTAssertTrue(res.uniqueVerified)

        var stAfter = stat()
        XCTAssertEqual(stat(f1.path, &stAfter), 0)
        XCTAssertEqual(stBefore.st_mtimespec.tv_sec, stAfter.st_mtimespec.tv_sec)
        XCTAssertEqual(stBefore.st_mtimespec.tv_nsec, stAfter.st_mtimespec.tv_nsec)
    }

    func testLuaPluginSandboxSafety() throws {
        let pluginDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("LightroomPlugin/Lucida.lrplugin")
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: pluginDir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "lua" }
        XCTAssertGreaterThanOrEqual(files.count, 4, "应包含 Info.lua / Init.lua / Main.lua / Bridge.lua / Json.lua")

        let forbiddenPatterns = [
            "package.", "os.getenv", "os.remove", "os.rename",
            "os.execute", "os.tmpname", "os.exit", "os.setlocale", "io.popen", "require("
        ]
        for file in files {
            let content = try String(contentsOf: file, encoding: .utf8)
            for (lineIdx, rawLine) in content.components(separatedBy: .newlines).enumerated() {
                let codePart = rawLine.components(separatedBy: "--").first ?? rawLine
                for forbidden in forbiddenPatterns {
                    XCTAssertFalse(
                        codePart.contains(forbidden),
                        "\(file.lastPathComponent):\(lineIdx + 1) 包含 Lightroom 沙箱禁止调用：\(forbidden)"
                    )
                }
            }
        }
    }

    func testLightroomIPCAtomicWriteAndCommands() throws {
        let sessDir = tmpDir.appendingPathComponent("session-test", isDirectory: true)
        try FileManager.default.createDirectory(at: sessDir, withIntermediateDirectories: true)

        let cmdURL = sessDir.appendingPathComponent("lr-cmd.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cmdURL.path))

        // 1. 目标文件尚不存在时原子写入（此前 replaceItemAt 在此处必抛 Error 260）
        try AtomicJSON.write(["id": "cmd-1", "cmd": "ping"], to: cmdURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: cmdURL.path))

        // 2. 目标文件已存在时原子覆写
        try AtomicJSON.write(["id": "cmd-2", "cmd": "set_gps"], to: cmdURL)
        let data = try Data(contentsOf: cmdURL)
        let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(parsed?["id"] as? String, "cmd-2")

        // 3. 完整 ping 往返测试
        let ipc = LightroomIPC(sessionDir: sessDir)
        ipc.startHeartbeat()
        defer { ipc.stopHeartbeat() }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sessDir.appendingPathComponent("app-heartbeat").path))

        // 模拟 Lightroom 侧异步响应 ping
        DispatchQueue.global(qos: .userInitiated).async {
            for _ in 0..<100 {
                if let d = try? Data(contentsOf: cmdURL),
                   let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   (o["cmd"] as? String) == "ping",
                   let respPath = o["respPath"] as? String {
                    try? AtomicJSON.write([
                        "ok": true,
                        "catalogPath": "/tmp/mock.lrcat",
                        "selectedCount": 3
                    ], to: URL(fileURLWithPath: respPath))
                    break
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
        }
        let pingRes = try ipc.requestPing(timeout: 3)
        XCTAssertEqual(pingRes.catalogPath, "/tmp/mock.lrcat")
        XCTAssertEqual(pingRes.selectedCount, 3)
    }

    func testLiveEndToEndAllStages() throws {
        guard ProcessInfo.processInfo.environment["LUCIDA_RUN_LIVE_E2E"] == "1" else { return }

        let fm = FileManager.default
        let e2eRoot = URL(fileURLWithPath: "/tmp/lucida-e2e-test", isDirectory: true)
        try? fm.removeItem(at: e2eRoot)
        try fm.createDirectory(at: e2eRoot, withIntermediateDirectories: true)

        let pool = ExifToolPool(size: 4)
        defer { pool.closeAll() }

        // 1. 真机 Lightroom Classic 实时会话握手（ping + refresh_selection）
        let ptrData = try Data(contentsOf: LightroomIPC.activeSessionPointerURL)
        let ptrObj = try XCTUnwrap(JSONSerialization.jsonObject(with: ptrData) as? [String: Any])
        let sessionDir = URL(fileURLWithPath: try XCTUnwrap(ptrObj["sessionDir"] as? String))
        let ipc = LightroomIPC(sessionDir: sessionDir)
        let ping = try ipc.requestPing(timeout: 10)
        XCTAssertFalse(ping.catalogPath.isEmpty, "LR ping 未返回编目路径")
        print("E2E_PING_OK\tcatalog=\(ping.catalogPath)\tselected=\(ping.selectedCount)")

        let refreshed = try ipc.requestRefreshSelection(timeout: 15)
        print("E2E_REFRESH_OK\tselected=\(refreshed.selectedPhotos.count)\tactiveFolder=\(refreshed.activeFolderPath ?? "")")

        // 2. 真机 Lightroom ExportSession + 双 PS + 40 核 Metal 1:1 Oklab 融合导出（只读源片，输出至 /tmp）
        let e2eSampleDir = ProcessInfo.processInfo.environment["LUCIDA_E2E_SAMPLE_DIR"] ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/SampleShoot/camera").path
        let srcRaw = URL(fileURLWithPath: e2eSampleDir).appendingPathComponent("SAMPLE.ARW")
        let srcDng = URL(fileURLWithPath: e2eSampleDir).appendingPathComponent("denoised/SAMPLE_DeepPrimeXD3.dng")
        XCTAssertTrue(fm.fileExists(atPath: srcRaw.path))
        XCTAssertTrue(fm.fileExists(atPath: srcDng.path))

        let lrOutDir = e2eRoot.appendingPathComponent("lr-live/final", isDirectory: true)
        let lrOutHeic = lrOutDir.appendingPathComponent("DSC02335_DeepPrimeXD3.heic")
        let lrExported = try RenderPipeline.runExport(
            items: [RenderPipeline.ExportItem(index: 1, sourceRaw: srcRaw, dngURL: srcDng, outputHeic: lrOutHeic)],
            useDenoised: true,
            colorSpace: .displayP3,
            heicQuality: 85,
            updatedGPSSources: [],
            ipc: ipc,
            exifPool: pool,
            isCancelled: { false },
            progress: { _, _, _ in }
        )
        XCTAssertEqual(lrExported.count, 1)
        let lrMeta = try pool.readTags(files: [lrOutHeic], tags: ["ImageWidth", "ImageHeight", "XMP-xmpMM:InstanceID", "ICC_Profile:ProfileDescription"])
        let lrRec = try XCTUnwrap(lrMeta[lrOutHeic.path])
        let lrIID = (lrRec["XMP-xmpMM:InstanceID"] as? String) ?? ""
        XCTAssertTrue(lrIID.hasPrefix("xmp.iid:"), "LR 导出成片缺少新 InstanceID")
        print("E2E_LR_EXPORT_OK\theic=\(lrOutHeic.path)\tiid=\(lrIID)")

        // 3. 独立克隆场次全模块实测（GPS -> PureRAW 6 降噪 -> 独立模式导出 -> 刷新实例 ID）
        let cloneShoot = e2eRoot.appendingPathComponent("20991231-Lucida测试场次", isDirectory: true)
        let cloneCam = cloneShoot.appendingPathComponent("a7r6", isDirectory: true)
        let cloneDenoised = cloneCam.appendingPathComponent("denoised", isDirectory: true)
        let cloneFinal = cloneCam.appendingPathComponent("final", isDirectory: true)
        try fm.createDirectory(at: cloneCam, withIntermediateDirectories: true)

        let clonedRaw = cloneCam.appendingPathComponent("DSC02335.ARW")
        let clonedXmp = cloneCam.appendingPathComponent("DSC02335.xmp")
        let clonedAcr = cloneCam.appendingPathComponent("DSC02335.acr")
        try DngAdapter.cloneAPFS(from: srcRaw, to: clonedRaw)
        if let x = DngAdapter.sidecar(for: srcRaw, ext: ".xmp") { try DngAdapter.cloneAPFS(from: x, to: clonedXmp) }
        if let a = DngAdapter.sidecar(for: srcRaw, ext: ".acr") { try DngAdapter.cloneAPFS(from: a, to: clonedAcr) }

        // 3.1 实测 01 定位标签：先清零克隆片 GPS，构造匹配拍摄时刻的 GPX 并写入
        let dtMeta = try pool.readTags(files: [clonedRaw], tags: ["DateTimeOriginal"])
        let dtRaw = (dtMeta[clonedRaw.path]?["ExifIFD:DateTimeOriginal"] as? String) ?? "2026:11:29 19:00:00"
        let dfIn = DateFormatter()
        dfIn.dateFormat = "yyyy:MM:dd HH:mm:ss"
        dfIn.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        let shotDate = dfIn.date(from: dtRaw) ?? Date()
        let dfIso = ISO8601DateFormatter()
        dfIso.timeZone = TimeZone(secondsFromGMT: 0)
        let tBefore = dfIso.string(from: shotDate.addingTimeInterval(-60))
        let tAfter = dfIso.string(from: shotDate.addingTimeInterval(60))
        let gpxURL = cloneShoot.appendingPathComponent("20991231.gpx")
        let gpxXml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="LucidaE2E">
          <trk><name>Test</name><trkseg>
            <trkpt lat="24.445566" lon="118.082233"><ele>12.5</ele><time>\(tBefore)</time></trkpt>
            <trkpt lat="24.445566" lon="118.082233"><ele>12.5</ele><time>\(tAfter)</time></trkpt>
          </trkseg></trk>
        </gpx>
        """
        try gpxXml.write(to: gpxURL, atomically: true, encoding: .utf8)
        _ = try pool.withWorker { try $0.execute(["-overwrite_original", "-GPS:all=", clonedRaw.path]) }
        let preGps = try pool.precheckGPS(files: [clonedRaw])
        XCTAssertEqual(preGps.missing, 1)

        let geoRes = try pool.applyGeotag(files: [clonedRaw], gpxURL: gpxURL, timezone: "+08:00") { _, _, _, _ in }
        XCTAssertEqual(geoRes.tagged, 1)
        XCTAssertEqual(geoRes.unmatched, 0)
        XCTAssertNotNil(geoRes.locations[clonedRaw.path])
        let postGps = try pool.precheckGPS(files: [clonedRaw])
        XCTAssertEqual(postGps.tagged, 1)
        print("E2E_GEOTAG_OK\tlat=\(geoRes.locations[clonedRaw.path]?.lat ?? 0)\tlon=\(geoRes.locations[clonedRaw.path]?.lon ?? 0)")

        // 3.2 实测 02 PureRAW 6 智能降噪（强制关闭光学矫正 + 偏好设置 100% 恢复校验）
        XCTAssertFalse(PureRawRunner.isRunning(), "测试前 PureRAW 6 正在运行，中止以避免干扰用户任务")
        let dxoSupport = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/DxO_Labs/DxO PureRAW 6")
        let presetsBefore = try? Data(contentsOf: dxoSupport.appendingPathComponent("ProcessingPresets.json"))
        let renamingBefore = try? Data(contentsOf: dxoSupport.appendingPathComponent("RenamingPresets.json"))

        let dngs = try PureRawRunner.runBatch(
            sources: [clonedRaw],
            denoisedDir: cloneDenoised,
            model: .deepPrimeXD3,
            luminance: 70,
            details: 65,
            exifPool: pool,
            isCancelled: { false },
            progress: { _, _, _ in }
        )
        XCTAssertEqual(dngs.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: dngs[0].path))
        let dngAcr = dngs[0].deletingPathExtension().appendingPathExtension("acr")
        XCTAssertTrue(fm.fileExists(atPath: dngAcr.path), "降噪 DNG 旁缺少适配后的 .acr")
        let presetsAfter = try? Data(contentsOf: dxoSupport.appendingPathComponent("ProcessingPresets.json"))
        let renamingAfter = try? Data(contentsOf: dxoSupport.appendingPathComponent("RenamingPresets.json"))
        XCTAssertEqual(presetsBefore, presetsAfter, "PureRAW ProcessingPresets.json 未能完整恢复")
        XCTAssertEqual(renamingBefore, renamingAfter, "PureRAW RenamingPresets.json 未能完整恢复")
        print("E2E_PURERAW_OK\tdng=\(dngs[0].lastPathComponent)")

        // 3.3 实测 03 独立模式导出成片（无 LR IPC，走双 PS Camera Raw + Metal 1:1 融合）
        let standaloneOutHeic = cloneFinal.appendingPathComponent("DSC02335_DeepPrimeXD3.heic")
        let standaloneOut = try RenderPipeline.runStandaloneExport(
            items: [RenderPipeline.ExportItem(index: 1, sourceRaw: clonedRaw, dngURL: dngs[0], outputHeic: standaloneOutHeic)],
            useDenoised: true,
            colorSpace: .displayP3,
            heicQuality: 85,
            updatedGPSSources: [clonedRaw.path],
            exifPool: pool,
            isCancelled: { false },
            progress: { _, _, _ in }
        )
        XCTAssertEqual(standaloneOut.count, 1)
        XCTAssertTrue(fm.fileExists(atPath: standaloneOutHeic.path))
        print("E2E_STANDALONE_EXPORT_OK\theic=\(standaloneOutHeic.lastPathComponent)")

        // 3.4 实测 04 刷新实例 ID（保纳秒 mtime + 新旧零重合）
        var stBefore = stat()
        XCTAssertEqual(stat(standaloneOutHeic.path, &stBefore), 0)
        let iidRes = try pool.refreshInstanceIDs(files: [standaloneOutHeic]) { _, _ in }
        XCTAssertEqual(iidRes.refreshed, 1)
        XCTAssertTrue(iidRes.uniqueVerified)
        var stAfter = stat()
        XCTAssertEqual(stat(standaloneOutHeic.path, &stAfter), 0)
        XCTAssertEqual(stBefore.st_mtimespec.tv_sec, stAfter.st_mtimespec.tv_sec)
        XCTAssertEqual(stBefore.st_mtimespec.tv_nsec, stAfter.st_mtimespec.tv_nsec)
        print("E2E_REFRESH_IID_OK\trefreshed=1\tmtimePreserved=true")

        // 3.5 实测 05 照片库只读联调（核验 Photos.sqlite 连通性与时间排序）
        let dbURL = try PhotosImporter.activePhotosDatabase()
        XCTAssertTrue(fm.fileExists(atPath: dbURL.path))
        let sorted = PhotosImporter.sortChronologically([standaloneOutHeic, lrOutHeic], exifPool: pool)
        XCTAssertEqual(sorted.count, 2)
        print("E2E_PHOTOS_READONLY_OK\tdb=\(dbURL.lastPathComponent)")
    }

    func testMergeXmpPayloadOpticsMarkerAndLookPreservation() throws {
        let srcXmpStr = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
           xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
           xmlns:aux="http://ns.adobe.com/exif/1.0/aux/"
           aux:LensDistortInfo="1040012110/1073741824 23713683/1073741824 0/1 0/1"
           crs:CameraProfile="Adobe Standard"
           crs:LensProfileEnable="1"
           crs:LensProfileFilename="SONY (Sony FE 20-70mm F4 G) - RAW.lcp"
           crs:Sharpness="40">
           <crs:Look>
            <rdf:Description crs:Name="Adobe Color" crs:UUID="B952C231111CD8E0ECCF14B86BAA7077"/>
           </crs:Look>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let srcXmpURL = tmpDir.appendingPathComponent("src_optics.xmp")
        try srcXmpStr.write(to: srcXmpURL, atomically: true, encoding: .utf8)

        // 1. 明室关闭光学矫正生成的新 DNG（带 Lucida NoOptics 标记，无 aux:LensDistortInfo）-> 必须保留 LensProfileEnable=1
        let dngLucidaNoOptics = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:CreatorTool="DxO PureRAW 6 (Lucida NoOptics)"/>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let (p1, opt1) = try DngAdapter.mergeXmpPayload(destBytes: Data(dngLucidaNoOptics.utf8), srcXmpURL: srcXmpURL, dngName: "A_DeepPrimeXD3.dng")
        XCTAssertFalse(opt1, "Lucida NoOptics 标记的 DNG 不应被判定为已做光学矫正")
        let s1 = String(data: p1, encoding: .utf8) ?? ""
        XCTAssertTrue(s1.contains(#"crs:LensProfileEnable="1""#), "应保留原片 LensProfileEnable=1")
        XCTAssertTrue(s1.contains(#"crs:Sharpness="40""#), "应 100% 忠于用户原片 Sharpness=40")
        XCTAssertTrue(s1.contains(#"crs:Name="Adobe Color""#), "应完整保留嵌套 <crs:Look> 子节点")

        // 2. 已有 aux:LensDistortInfo 的 DNG（如 20261129 场次关闭光学矫正生成）-> 保留 LensProfileEnable=1
        let dngWithLens = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:aux="http://ns.adobe.com/exif/1.0/aux/" xmp:CreatorTool="DxO PureRAW 6" aux:LensDistortInfo="1/1 0/1 0/1 0/1"/>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let (p2, opt2) = try DngAdapter.mergeXmpPayload(destBytes: Data(dngWithLens.utf8), srcXmpURL: srcXmpURL, dngName: "B_DeepPrimeXD3.dng")
        XCTAssertFalse(opt2)
        XCTAssertTrue((String(data: p2, encoding: .utf8) ?? "").contains(#"crs:LensProfileEnable="1""#))

        // 3. 历史手动开启 PureRAW 光学矫正的原始 DNG（无 Lucida NoOptics 且无镜头畸变属性）-> 必须关闭二次矫正 LensProfileEnable=0
        let dngLegacyOptics = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:CreatorTool="DxO PureRAW 6"/>
         </rdf:RDF>
        </x:xmpmeta>
        """
        let (p3, opt3) = try DngAdapter.mergeXmpPayload(destBytes: Data(dngLegacyOptics.utf8), srcXmpURL: srcXmpURL, dngName: "C_DeepPrimeXD3.dng")
        XCTAssertTrue(opt3)
        XCTAssertTrue((String(data: p3, encoding: .utf8) ?? "").contains(#"crs:LensProfileEnable="0""#))
    }

    /// 验证 Photoshop 智能通道避让与用完自动无痕退出安全门禁（全 6 种用户修图边界场景）
    func testPhotoshopLaneSelectionAndAutoQuitSafety() throws {
        let ps26 = RenderPipeline.PhotoshopLane(name: "PS2026", appPath: "/Applications/Adobe Photoshop 2026/Adobe Photoshop 2026.app")
        let ps27 = RenderPipeline.PhotoshopLane(name: "PS2027", appPath: "/Applications/Adobe Photoshop 2027/Adobe Photoshop 2027.app")

        // 1. 两个 PS 均未启动 -> 双路并行启用，且均非共享模式
        let d1 = try RenderPipeline.selectLanesForJob([
            .init(lane: ps26, wasRunningBefore: false, openDocumentCount: 0),
            .init(lane: ps27, wasRunningBefore: false, openDocumentCount: 0),
        ])
        XCTAssertEqual(d1.chosenProbes.map(\.lane), [ps26, ps27])
        XCTAssertFalse(d1.sharedWithUserDocuments)

        // 2. 用户正在 PS2026 修图（docs=2），PS2027 未启动 -> 100% 绕开 PS2026，仅用 PS2027
        let d2 = try RenderPipeline.selectLanesForJob([
            .init(lane: ps26, wasRunningBefore: true, openDocumentCount: 2),
            .init(lane: ps27, wasRunningBefore: false, openDocumentCount: 0),
        ])
        XCTAssertEqual(d2.chosenProbes.map(\.lane), [ps27])
        XCTAssertFalse(d2.sharedWithUserDocuments)

        // 3. 用户原本已开 PS2026（空闲 docs=0），PS2027 未启动 -> 双路并用；但仅 PS2027 属于 Lucida 新唤醒
        let d3 = try RenderPipeline.selectLanesForJob([
            .init(lane: ps26, wasRunningBefore: true, openDocumentCount: 0),
            .init(lane: ps27, wasRunningBefore: false, openDocumentCount: 0),
        ])
        XCTAssertEqual(d3.chosenProbes.map(\.lane), [ps26, ps27])
        XCTAssertFalse(d3.sharedWithUserDocuments)

        // 4. PS2026 正打开模态弹窗阻塞（docs=nil），PS2027 未启动 -> 自动绕开阻塞的 PS2026
        let d4 = try RenderPipeline.selectLanesForJob([
            .init(lane: ps26, wasRunningBefore: true, openDocumentCount: nil),
            .init(lane: ps27, wasRunningBefore: false, openDocumentCount: 0),
        ])
        XCTAssertEqual(d4.chosenProbes.map(\.lane), [ps27])
        XCTAssertFalse(d4.sharedWithUserDocuments)

        // 5. 全部可用 PS 均打开了用户文档 -> 降级进入安全共享模式
        let d5 = try RenderPipeline.selectLanesForJob([
            .init(lane: ps26, wasRunningBefore: true, openDocumentCount: 1),
            .init(lane: ps27, wasRunningBefore: true, openDocumentCount: 3),
        ])
        XCTAssertEqual(d5.chosenProbes.map(\.lane), [ps26, ps27])
        XCTAssertTrue(d5.sharedWithUserDocuments)

        // 6. 全部可用 PS 均被模态弹窗阻塞 -> 抛出清晰提示错误
        XCTAssertThrowsError(try RenderPipeline.selectLanesForJob([
            .init(lane: ps26, wasRunningBefore: true, openDocumentCount: nil),
        ]))

        // 7. 自动退出安全铁律：仅当「由 Lucida 唤醒」且「实时文档数 == 0」才允许退出
        XCTAssertTrue(RenderPipeline.shouldAutoQuitLane(launchedByLucida: true, currentOpenDocuments: 0))
        XCTAssertFalse(RenderPipeline.shouldAutoQuitLane(launchedByLucida: false, currentOpenDocuments: 0))
        XCTAssertFalse(RenderPipeline.shouldAutoQuitLane(launchedByLucida: true, currentOpenDocuments: 1))
        XCTAssertFalse(RenderPipeline.shouldAutoQuitLane(launchedByLucida: true, currentOpenDocuments: nil))
    }
}
