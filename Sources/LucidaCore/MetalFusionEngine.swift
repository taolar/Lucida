import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import Darwin

/// 原生 16-bit 色彩转换与 10-bit 硬件 HEIC 极速直出引擎（单源零伪影、零双图融合重影）
public final class MetalFusionEngine {
    public static let shared = MetalFusionEngine()

    private let bmpInfo16 = CGBitmapInfo.byteOrder16Little.rawValue | CGImageAlphaInfo.noneSkipLast.rawValue

    public struct FusionStats: Sendable {
        public let width: Int
        public let height: Int
        public let decodeSeconds: Double
        public let gpuSeconds: Double
        public let encodeSeconds: Double
        public let totalSeconds: Double
    }

    private init() {}

    private func pageAlignedAlloc(bytes: Int) -> (UnsafeMutableRawPointer, Int) {
        var ptr: UnsafeMutableRawPointer? = nil
        let pageSize = Int(getpagesize())
        let aligned = ((max(1, bytes) + pageSize - 1) / pageSize) * pageSize
        posix_memalign(&ptr, pageSize, aligned)
        return (ptr!, aligned)
    }

    private func loadOrientedCGImage(url: URL) -> CGImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let src = CGImageSourceCreateWithURL(url as CFURL, opts as CFDictionary) else { return nil }
        let props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        let orient = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        guard let rawCG = CGImageSourceCreateImageAtIndex(src, 0, opts as CFDictionary) else { return nil }
        if orient == 1 { return rawCG }
        let maxDim = max(rawCG.width, rawCG.height)
        let tOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDim,
            kCGImageSourceShouldCache: false,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, tOpts as CFDictionary) ?? rawCG
    }

    private func cgColorSpace(for space: OutputColorSpace) -> CGColorSpace {
        switch space {
        case .displayP3: return CGColorSpace(name: CGColorSpace.displayP3)!
        case .sRGB: return CGColorSpace(name: CGColorSpace.sRGB)!
        }
    }

    private func writeHEIC(cgImage: CGImage, to url: URL, quality: Int) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil) else {
            throw LucidaError("无法创建 HEIC 输出目标：\(url.lastPathComponent)")
        }
        let q = max(0.01, min(1.0, Double(quality) / 100.0))
        let opts: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: q,
            kCGImagePropertyOrientation: 1,
        ]
        CGImageDestinationAddImage(dest, cgImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw LucidaError("硬件 HEIC 编码失败：\(url.lastPathComponent)")
        }
    }

    /// 单源直出模式：原生 16-bit 色彩空间对齐 + 10-bit 硬件 HEIC 编码
    public func encodeDirect(
        sourceTiff: URL,
        outputHeic: URL,
        quality: Int,
        colorSpace: OutputColorSpace
    ) throws -> FusionStats {
        let t0 = CFAbsoluteTimeGetCurrent()
        guard let cg = loadOrientedCGImage(url: sourceTiff) else {
            throw LucidaError("无法读取源 TIFF：\(sourceTiff.lastPathComponent)")
        }
        let W = cg.width, H = cg.height
        let targetCS = cgColorSpace(for: colorSpace)
        let tDecode = CFAbsoluteTimeGetCurrent() - t0

        let tEnc0 = CFAbsoluteTimeGetCurrent()
        if cg.colorSpace?.name == targetCS.name {
            try writeHEIC(cgImage: cg, to: outputHeic, quality: quality)
        } else {
            let (buf, _) = pageAlignedAlloc(bytes: W * H * 8)
            defer { free(buf) }
            guard let ctx = CGContext(data: buf, width: W, height: H, bitsPerComponent: 16, bytesPerRow: W * 8, space: targetCS, bitmapInfo: bmpInfo16) else {
                throw LucidaError("无法创建编码色彩上下文")
            }
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: W, height: H))
            guard let converted = ctx.makeImage() else { throw LucidaError("色彩空间转换失败") }
            try writeHEIC(cgImage: converted, to: outputHeic, quality: quality)
        }
        let tEnc = CFAbsoluteTimeGetCurrent() - tEnc0
        return FusionStats(width: W, height: H, decodeSeconds: tDecode, gpuSeconds: 0, encodeSeconds: tEnc, totalSeconds: CFAbsoluteTimeGetCurrent() - t0)
    }
}
