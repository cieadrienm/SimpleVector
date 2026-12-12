import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import zlib

// MARK: - Encoded Image Candidate

public struct PDFImageCandidate: Sendable {
    public let width: Int
    public let height: Int
    public let bitsPerComponent: Int
    public let colorSpaceValue: PDFValue
    public let filterValue: PDFValue?
    public let decodeParmsValue: PDFValue?
    public let streamData: Data
    public let codecLabel: String
    public let colorSpaceLabel: String
    public let ssim: Double
    public let targetDPI: Double?
    public let strategyNote: String
    public let isOriginal: Bool
    public let dropSoftMask: Bool

    public var byteCount: Int { streamData.count }
}

// MARK: - Adaptive Image Optimizer

public enum PDFImageOptimizer {

    /// Computes target pixel dimensions given effective DPI and max DPI, never upscaling.
    public static func targetDimensions(
        width: Int,
        height: Int,
        effectiveDPI: Double?,
        maxDPI: Double
    ) -> (width: Int, height: Int, targetDPI: Double?) {
        guard let eff = effectiveDPI, eff > maxDPI * 1.08, maxDPI > 16 else {
            return (width, height, effectiveDPI)
        }
        let scale = maxDPI / eff
        let newW = max(16, Int(round(Double(width) * scale)))
        let newH = max(16, Int(round(Double(height) * scale)))
        if newW >= width && newH >= height {
            return (width, height, effectiveDPI)
        }
        return (newW, newH, maxDPI)
    }

    /// Generates the single best candidate for an image under the given non-target-size options.
    public static func optimizeImage(
        _ img: PDFAnalyzedImage,
        originalDict: [String: PDFValue],
        originalData: Data,
        options: PDFOptimizationOptions
    ) -> PDFImageCandidate {
        let originalCand = makeOriginalCandidate(img: img, dict: originalDict, data: originalData)
        guard options.optimizeImages, img.isDecodable else { return originalCand }

        // Preserve CMYK untouched when CMYK->sRGB conversion is disabled
        if img.isCMYK && !options.convertCMYKToSRGB {
            return originalCand
        }

        // 1. Soft Mask (/SMask) handling
        if img.isSoftMask {
            guard options.optimizeSoftMasks else { return originalCand }
            if img.isFullyOpaqueAlpha {
                return PDFImageCandidate(
                    width: img.width,
                    height: img.height,
                    bitsPerComponent: 1,
                    colorSpaceValue: .name("DeviceGray"),
                    filterValue: .name("FlateDecode"),
                    decodeParmsValue: nil,
                    streamData: Data(),
                    codecLabel: L("Supprimé (opaque)", "Dropped (opaque)"),
                    colorSpaceLabel: "None",
                    ssim: 1.0,
                    targetDPI: img.effectiveDPI,
                    strategyNote: L("Masque alpha 100 % opaque supprimé sans perte", "100% opaque alpha mask removed losslessly"),
                    isOriginal: false,
                    dropSoftMask: true
                )
            }
            if img.isBinaryAlpha, let mono = encodeMonochrome1BitFlate(rgba: img.rgbaPixels, width: img.width, height: img.height, threshold: 128) {
                if mono.streamData.count < originalData.count {
                    return mono
                }
            }
            if let gray = encodeGrayFlate(rgba: img.rgbaPixels, width: img.width, height: img.height, targetDPI: img.effectiveDPI, note: L("Masque alpha Flate-9", "Alpha mask Flate-9")) {
                if gray.streamData.count < originalData.count {
                    return gray
                }
            }
            return originalCand
        }

        // 2. Lossless preset: only strictly lossless transforms (indexed, fake RGB -> gray, Flate-9)
        if options.preset == .lossless {
            return bestLosslessCandidate(img: img, original: originalCand, options: options)
        }

        // 3. Content-aware strategy by detected class
        switch img.imageClass {
        case .graphic:
            return optimizeGraphic(img: img, original: originalCand, options: options)

        case .monochromeScan:
            return optimizeMonochromeScan(img: img, original: originalCand, options: options)

        case .grayscalePhoto:
            return optimizeGrayscalePhoto(img: img, original: originalCand, options: options)

        case .photo:
            return optimizePhoto(img: img, original: originalCand, options: options)

        case .softMask:
            return originalCand
        }
    }

    /// Generates a Pareto-optimal ladder of candidates sorted from highest quality (index 0) to smallest size.
    /// Used by `PDFTargetSizeSolver` for global Lagrangian rate-distortion allocation.
    public static func generateParetoCandidates(
        for img: PDFAnalyzedImage,
        originalDict: [String: PDFValue],
        originalData: Data,
        options: PDFOptimizationOptions
    ) -> [PDFImageCandidate] {
        let originalCand = makeOriginalCandidate(img: img, dict: originalDict, data: originalData)
        guard options.optimizeImages, img.isDecodable else { return [originalCand] }
        if img.isCMYK && !options.convertCMYKToSRGB { return [originalCand] }

        if img.isSoftMask {
            let best = optimizeImage(img, originalDict: originalDict, originalData: originalData, options: options)
            return [best]
        }

        var pool: [PDFImageCandidate] = [originalCand]

        // Always include best lossless option if smaller
        let lossless = bestLosslessCandidate(img: img, original: originalCand, options: options)
        if !lossless.isOriginal && lossless.byteCount < originalCand.byteCount {
            pool.append(lossless)
        }

        switch img.imageClass {
        case .graphic:
            // Try lossless at reduced DPIs first, then high-quality JPEG only as last resort for tight budgets
            let dpis: [Double] = [240, 180, 144, 110]
            for dpi in dpis {
                let (tw, th, tdpi) = targetDimensions(width: img.width, height: img.height, effectiveDPI: img.effectiveDPI, maxDPI: dpi)
                guard tw < img.width || th < img.height else { continue }
                if let resized = PDFImageAnalyzer.resampleRGBA(img.rgbaPixels, srcW: img.width, srcH: img.height, dstW: tw, dstH: th) {
                    if let rgbFlate = encodeRGBFlate(rgba: resized, width: tw, height: th, targetDPI: tdpi, note: L("Graphique Flate \(Int(dpi)) DPI", "Graphic Flate \(Int(dpi)) DPI")) {
                        let ssim = PDFImageAnalyzer.computeSSIM(refRGBA: img.rgbaPixels, refW: img.width, refH: img.height, candRGBA: resized, candW: tw, candH: th)
                        pool.append(withSSIM(rgbFlate, ssim: ssim))
                    }
                }
            }
            // Also allow high-quality JPEG for huge screenshots if target size requires it
            if originalData.count > 40_000 {
                for (dpi, q) in [(180.0, 0.88), (150.0, 0.80), (120.0, 0.70)] {
                    if let cand = buildJPEGCandidate(img: img, maxDPI: dpi, quality: q, grayscale: false) {
                        pool.append(cand)
                    }
                }
            }

        case .monochromeScan:
            if options.allowMonochrome1Bit {
                for dpi in [300.0, 220.0, 160.0] {
                    let (tw, th, tdpi) = targetDimensions(width: img.width, height: img.height, effectiveDPI: img.effectiveDPI, maxDPI: dpi)
                    let pixels = (tw == img.width && th == img.height)
                        ? img.rgbaPixels
                        : (PDFImageAnalyzer.resampleRGBA(img.rgbaPixels, srcW: img.width, srcH: img.height, dstW: tw, dstH: th) ?? img.rgbaPixels)
                    if let mono = encodeMonochrome1BitFlate(rgba: pixels, width: tw, height: th, threshold: 170, targetDPI: tdpi) {
                        let reconstructed = expand1BitForSSIM(mono.streamData, width: tw, height: th)
                        let ssim = reconstructed.map {
                            PDFImageAnalyzer.computeSSIM(refRGBA: img.rgbaPixels, refW: img.width, refH: img.height, candRGBA: $0, candW: tw, candH: th)
                        } ?? 0.96
                        pool.append(withSSIM(mono, ssim: ssim))
                    }
                }
            }
            for (dpi, q) in [(220.0, 0.80), (150.0, 0.68)] {
                if let cand = buildJPEGCandidate(img: img, maxDPI: dpi, quality: q, grayscale: true) {
                    pool.append(cand)
                }
            }

        case .grayscalePhoto, .photo:
            let isGray = (img.imageClass == .grayscalePhoto) || (options.convertFakeRGBToGray && img.isEffectivelyGrayscale)
            let operatingPoints: [(Double, Double)] = [
                (260, 0.90),
                (220, 0.85),
                (180, 0.80),
                (150, 0.74),
                (125, 0.66),
                (100, 0.58),
                (85, 0.50),
                (72, 0.42),
            ]
            for (dpi, q) in operatingPoints {
                if let cand = buildJPEGCandidate(img: img, maxDPI: dpi, quality: q, grayscale: isGray) {
                    pool.append(cand)
                }
            }

        case .softMask:
            break
        }

        return pruneToParetoFrontier(pool)
    }

    // MARK: - Per-Class Optimization Strategies

    private static func bestLosslessCandidate(
        img: PDFAnalyzedImage,
        original: PDFImageCandidate,
        options: PDFOptimizationOptions
    ) -> PDFImageCandidate {
        var best = original

        // Fake RGB -> DeviceGray 8-bit Flate (100% lossless)
        if options.convertFakeRGBToGray && img.isEffectivelyGrayscale {
            if let gray = encodeGrayFlate(
                rgba: img.rgbaPixels,
                width: img.width,
                height: img.height,
                targetDPI: img.effectiveDPI,
                note: L("Faux RGB converti en DeviceGray sans perte", "Fake RGB converted to lossless DeviceGray")
            ), gray.byteCount < best.byteCount {
                best = gray
            }
        }

        // Exact palette <= 256 -> Indexed 4-bit or 8-bit Flate (100% lossless)
        if img.exactColorCount <= 256 {
            if let indexed = encodeIndexedFlate(
                rgba: img.rgbaPixels,
                width: img.width,
                height: img.height,
                targetDPI: img.effectiveDPI
            ), indexed.byteCount < best.byteCount {
                best = indexed
            }
        }

        // RGB Flate-9 + Predictor 15 (only if original wasn't JPEG)
        if !img.originalCodec.contains("DCT") && !img.originalCodec.contains("JPX") {
            if let rgbFlate = encodeRGBFlate(
                rgba: img.rgbaPixels,
                width: img.width,
                height: img.height,
                targetDPI: img.effectiveDPI,
                note: L("Recompression Flate-9 + Prédicteur PNG sans perte", "Lossless Flate-9 + PNG Predictor recompression")
            ), rgbFlate.byteCount < best.byteCount {
                best = rgbFlate
            }
        }

        return best
    }

    private static func optimizeGraphic(
        img: PDFAnalyzedImage,
        original: PDFImageCandidate,
        options: PDFOptimizationOptions
    ) -> PDFImageCandidate {
        var best = bestLosslessCandidate(img: img, original: original, options: options)

        let (tw, th, tdpi) = targetDimensions(
            width: img.width,
            height: img.height,
            effectiveDPI: img.effectiveDPI,
            maxDPI: options.graphicMaxDPI
        )
        let workingRGBA: [UInt8]
        if tw < img.width || th < img.height {
            workingRGBA = PDFImageAnalyzer.resampleRGBA(img.rgbaPixels, srcW: img.width, srcH: img.height, dstW: tw, dstH: th) ?? img.rgbaPixels
        } else {
            workingRGBA = img.rgbaPixels
        }

        if tw < img.width || th < img.height {
            if let idx = encodeIndexedFlate(rgba: workingRGBA, width: tw, height: th, targetDPI: tdpi),
               idx.byteCount < best.byteCount {
                let ssim = PDFImageAnalyzer.computeSSIM(refRGBA: img.rgbaPixels, refW: img.width, refH: img.height, candRGBA: workingRGBA, candW: tw, candH: th)
                best = withSSIM(idx, ssim: ssim)
            } else if let rgbFlate = encodeRGBFlate(rgba: workingRGBA, width: tw, height: th, targetDPI: tdpi, note: L("Graphique rééchantillonné Flate-9", "Resampled graphic Flate-9")),
                      rgbFlate.byteCount < best.byteCount {
                let ssim = PDFImageAnalyzer.computeSSIM(refRGBA: img.rgbaPixels, refW: img.width, refH: img.height, candRGBA: workingRGBA, candW: tw, candH: th)
                best = withSSIM(rgbFlate, ssim: ssim)
            }
        }

        // If preserveGraphicsLossless is off, allow high-quality JPEG if dramatically smaller
        if !options.preserveGraphicsLossless {
            if let jpeg = buildJPEGCandidate(img: img, maxDPI: options.graphicMaxDPI, quality: max(0.88, options.photoJPEGQuality), grayscale: false),
               jpeg.byteCount < Int(Double(best.byteCount) * 0.65), jpeg.ssim >= 0.985 {
                best = jpeg
            }
        }

        return best
    }

    private static func optimizeMonochromeScan(
        img: PDFAnalyzedImage,
        original: PDFImageCandidate,
        options: PDFOptimizationOptions
    ) -> PDFImageCandidate {
        var best = bestLosslessCandidate(img: img, original: original, options: options)

        let (tw, th, tdpi) = targetDimensions(
            width: img.width,
            height: img.height,
            effectiveDPI: img.effectiveDPI,
            maxDPI: options.monochromeMaxDPI
        )
        let workingRGBA = (tw < img.width || th < img.height)
            ? (PDFImageAnalyzer.resampleRGBA(img.rgbaPixels, srcW: img.width, srcH: img.height, dstW: tw, dstH: th) ?? img.rgbaPixels)
            : img.rgbaPixels

        if options.allowMonochrome1Bit,
           let mono = encodeMonochrome1BitFlate(rgba: workingRGBA, width: tw, height: th, threshold: 170, targetDPI: tdpi),
           mono.byteCount < best.byteCount {
            let recon = expand1BitForSSIM(mono.streamData, width: tw, height: th)
            let ssim = recon.map {
                PDFImageAnalyzer.computeSSIM(refRGBA: img.rgbaPixels, refW: img.width, refH: img.height, candRGBA: $0, candW: tw, candH: th)
            } ?? 0.96
            if ssim >= 0.92 {
                best = withSSIM(mono, ssim: ssim)
            }
        }

        if let grayFlate = encodeGrayFlate(rgba: workingRGBA, width: tw, height: th, targetDPI: tdpi, note: L("Scan N&B DeviceGray Flate-9", "B&W scan DeviceGray Flate-9")),
           grayFlate.byteCount < best.byteCount {
            let ssim = PDFImageAnalyzer.computeSSIM(refRGBA: img.rgbaPixels, refW: img.width, refH: img.height, candRGBA: workingRGBA, candW: tw, candH: th)
            best = withSSIM(grayFlate, ssim: ssim)
        }

        return best
    }

    private static func optimizeGrayscalePhoto(
        img: PDFAnalyzedImage,
        original: PDFImageCandidate,
        options: PDFOptimizationOptions
    ) -> PDFImageCandidate {
        var best = bestLosslessCandidate(img: img, original: original, options: options)
        var q = options.photoJPEGQuality
        if var cand = buildJPEGCandidate(img: img, maxDPI: options.photoMaxDPI, quality: q, grayscale: true) {
            if cand.ssim < options.photoTargetSSIM && q < 0.93 {
                q = min(0.95, q + 0.08)
                if let bumped = buildJPEGCandidate(img: img, maxDPI: options.photoMaxDPI, quality: q, grayscale: true) {
                    cand = bumped
                }
            }
            if cand.byteCount < best.byteCount {
                best = cand
            }
        }
        return best
    }

    private static func optimizePhoto(
        img: PDFAnalyzedImage,
        original: PDFImageCandidate,
        options: PDFOptimizationOptions
    ) -> PDFImageCandidate {
        var best = original
        let useGray = options.convertFakeRGBToGray && img.isEffectivelyGrayscale
        var q = options.photoJPEGQuality
        if var cand = buildJPEGCandidate(img: img, maxDPI: options.photoMaxDPI, quality: q, grayscale: useGray) {
            // SSIM guard: bump quality once if below target SSIM
            if cand.ssim < options.photoTargetSSIM && q < 0.93 {
                q = min(0.95, q + 0.07)
                if let bumped = buildJPEGCandidate(img: img, maxDPI: options.photoMaxDPI, quality: q, grayscale: useGray) {
                    cand = bumped
                }
            }
            if cand.byteCount < best.byteCount {
                best = cand
            }
        }
        return best
    }

    // MARK: - Low-Level Encoders

    private static func makeOriginalCandidate(
        img: PDFAnalyzedImage,
        dict: [String: PDFValue],
        data: Data
    ) -> PDFImageCandidate {
        PDFImageCandidate(
            width: img.width,
            height: img.height,
            bitsPerComponent: img.bitsPerComponent,
            colorSpaceValue: dict["ColorSpace"] ?? .name("DeviceRGB"),
            filterValue: dict["Filter"],
            decodeParmsValue: dict["DecodeParms"],
            streamData: data,
            codecLabel: img.originalCodec,
            colorSpaceLabel: img.colorSpaceName,
            ssim: 1.0,
            targetDPI: img.effectiveDPI,
            strategyNote: L("Flux original conservé (déjà optimal)", "Original stream preserved (already optimal)"),
            isOriginal: true,
            dropSoftMask: false
        )
    }

    private static func buildJPEGCandidate(
        img: PDFAnalyzedImage,
        maxDPI: Double,
        quality: Double,
        grayscale: Bool
    ) -> PDFImageCandidate? {
        let (tw, th, tdpi) = targetDimensions(
            width: img.width,
            height: img.height,
            effectiveDPI: img.effectiveDPI,
            maxDPI: maxDPI
        )
        let workingRGBA: [UInt8]
        if tw < img.width || th < img.height {
            guard let resampled = PDFImageAnalyzer.resampleRGBA(img.rgbaPixels, srcW: img.width, srcH: img.height, dstW: tw, dstH: th) else {
                return nil
            }
            workingRGBA = resampled
        } else {
            workingRGBA = img.rgbaPixels
        }

        let cgImage: CGImage?
        if grayscale {
            var gray = [UInt8](repeating: 0, count: tw * th)
            for i in 0..<(tw * th) {
                let o = i * 4
                gray[i] = UInt8((Int(workingRGBA[o]) * 77 + Int(workingRGBA[o + 1]) * 150 + Int(workingRGBA[o + 2]) * 29) >> 8)
            }
            let cs = CGColorSpaceCreateDeviceGray()
            cgImage = CGDataProvider(data: Data(gray) as CFData).flatMap { provider in
                CGImage(
                    width: tw, height: th, bitsPerComponent: 8, bitsPerPixel: 8,
                    bytesPerRow: tw, space: cs,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
                )
            }
        } else {
            let cs = CGColorSpace(name: CGColorSpace.sRGB)!
            cgImage = CGDataProvider(data: Data(workingRGBA) as CFData).flatMap { provider in
                CGImage(
                    width: tw, height: th, bitsPerComponent: 8, bitsPerPixel: 32,
                    bytesPerRow: tw * 4, space: cs,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
                )
            }
        }

        guard let cgImg = cgImage else { return nil }
        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let props: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: max(0.25, min(0.98, quality))
        ]
        CGImageDestinationAddImage(dest, cgImg, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        let jpegData = outData as Data

        // Decode compressed JPEG back to compute true perceptual SSIM
        let ssim: Double
        if let src = CGImageSourceCreateWithData(jpegData as CFData, nil),
           let decImg = CGImageSourceCreateImageAtIndex(src, 0, nil),
           let decRGBA = PDFImageAnalyzer.renderCGImageToSRGBRGBA(decImg, width: tw, height: th) {
            ssim = PDFImageAnalyzer.computeSSIM(
                refRGBA: img.rgbaPixels, refW: img.width, refH: img.height,
                candRGBA: decRGBA, candW: tw, candH: th
            )
        } else {
            ssim = 0.95
        }

        let qPct = Int(round(quality * 100))
        let note: String
        if tw < img.width || th < img.height {
            note = L("Rééchantillonné \(Int(round(tdpi ?? maxDPI))) DPI + JPEG \(qPct) %", "Downsampled \(Int(round(tdpi ?? maxDPI))) DPI + JPEG \(qPct)%")
        } else {
            note = L("JPEG adaptatif \(qPct) %", "Adaptive JPEG \(qPct)%")
        }

        return PDFImageCandidate(
            width: tw,
            height: th,
            bitsPerComponent: 8,
            colorSpaceValue: .name(grayscale ? "DeviceGray" : "DeviceRGB"),
            filterValue: .name("DCTDecode"),
            decodeParmsValue: nil,
            streamData: jpegData,
            codecLabel: "JPEG (\(qPct)%)",
            colorSpaceLabel: grayscale ? "DeviceGray" : "DeviceRGB",
            ssim: ssim,
            targetDPI: tdpi,
            strategyNote: note,
            isOriginal: false,
            dropSoftMask: false
        )
    }

    private static func encodeIndexedFlate(
        rgba: [UInt8],
        width: Int,
        height: Int,
        targetDPI: Double?
    ) -> PDFImageCandidate? {
        let count = width * height
        guard count > 0, rgba.count >= count * 4 else { return nil }

        var colorToIndex: [UInt32: UInt8] = [:]
        var paletteRGB: [UInt8] = []
        colorToIndex.reserveCapacity(256)
        paletteRGB.reserveCapacity(768)

        var indices = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            let o = i * 4
            let r = rgba[o], g = rgba[o + 1], b = rgba[o + 2]
            let key = (UInt32(r) << 16) | (UInt32(g) << 8) | UInt32(b)
            if let existing = colorToIndex[key] {
                indices[i] = existing
            } else {
                let nextIdx = colorToIndex.count
                if nextIdx >= 256 { return nil }
                let idxByte = UInt8(nextIdx)
                colorToIndex[key] = idxByte
                paletteRGB.append(contentsOf: [r, g, b])
                indices[i] = idxByte
            }
        }

        let paletteCount = colorToIndex.count
        guard paletteCount >= 1 else { return nil }

        let bpc = paletteCount <= 16 ? 4 : 8
        let rawBytes: Data
        if bpc == 4 {
            let rowBytes = (width + 1) / 2
            var packed = Data(count: rowBytes * height)
            packed.withUnsafeMutableBytes { dstRaw in
                let dst = dstRaw.bindMemory(to: UInt8.self)
                for y in 0..<height {
                    let rOff = y * rowBytes
                    let srcRow = y * width
                    for x in Swift.stride(from: 0, to: width, by: 2) {
                        let hi = indices[srcRow + x] & 0x0F
                        let lo: UInt8 = (x + 1 < width) ? (indices[srcRow + x + 1] & 0x0F) : 0
                        dst[rOff + (x >> 1)] = (hi << 4) | lo
                    }
                }
            }
            rawBytes = packed
        } else {
            rawBytes = Data(indices)
        }

        let rawFlate = PDFStreamCodec.flateCompress(rawBytes, level: Z_BEST_COMPRESSION)
        let predBytes = PDFStreamCodec.applyPNGPredictor15(rawBytes, columns: width, colors: 1, bitsPerComponent: bpc)
        let predFlate = PDFStreamCodec.flateCompress(predBytes, level: Z_BEST_COMPRESSION)

        let chosenData: Data
        let decodeParms: PDFValue?
        if let pf = predFlate, let rf = rawFlate {
            if pf.count < rf.count {
                chosenData = pf
                decodeParms = .dict([
                    "Predictor": .int(15),
                    "Colors": .int(1),
                    "BitsPerComponent": .int(Int64(bpc)),
                    "Columns": .int(Int64(width)),
                ])
            } else {
                chosenData = rf
                decodeParms = nil
            }
        } else if let rf = rawFlate {
            chosenData = rf
            decodeParms = nil
        } else {
            return nil
        }

        let csVal: PDFValue = .array([
            .name("Indexed"),
            .name("DeviceRGB"),
            .int(Int64(paletteCount - 1)),
            .hexString(Data(paletteRGB)),
        ])

        return PDFImageCandidate(
            width: width,
            height: height,
            bitsPerComponent: bpc,
            colorSpaceValue: csVal,
            filterValue: .name("FlateDecode"),
            decodeParmsValue: decodeParms,
            streamData: chosenData,
            codecLabel: "Flate Indexed \(bpc)b",
            colorSpaceLabel: "Indexed(\(paletteCount))",
            ssim: 1.0,
            targetDPI: targetDPI,
            strategyNote: L("Palette indexée \(paletteCount) couleurs (\(bpc) bits) sans perte", "Lossless \(paletteCount)-color (\(bpc)-bit) indexed palette"),
            isOriginal: false,
            dropSoftMask: false
        )
    }

    private static func encodeGrayFlate(
        rgba: [UInt8],
        width: Int,
        height: Int,
        targetDPI: Double?,
        note: String
    ) -> PDFImageCandidate? {
        let count = width * height
        guard count > 0, rgba.count >= count * 4 else { return nil }
        var gray = Data(count: count)
        gray.withUnsafeMutableBytes { dstRaw in
            let dst = dstRaw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let o = i * 4
                dst[i] = UInt8((Int(rgba[o]) * 77 + Int(rgba[o + 1]) * 150 + Int(rgba[o + 2]) * 29) >> 8)
            }
        }

        let rawFlate = PDFStreamCodec.flateCompress(gray, level: Z_BEST_COMPRESSION)
        let predBytes = PDFStreamCodec.applyPNGPredictor15(gray, columns: width, colors: 1, bitsPerComponent: 8)
        let predFlate = PDFStreamCodec.flateCompress(predBytes, level: Z_BEST_COMPRESSION)

        let chosen: Data
        let parms: PDFValue?
        if let pf = predFlate, let rf = rawFlate, pf.count < rf.count {
            chosen = pf
            parms = .dict(["Predictor": .int(15), "Colors": .int(1), "BitsPerComponent": .int(8), "Columns": .int(Int64(width))])
        } else if let rf = rawFlate {
            chosen = rf
            parms = nil
        } else {
            return nil
        }

        return PDFImageCandidate(
            width: width,
            height: height,
            bitsPerComponent: 8,
            colorSpaceValue: .name("DeviceGray"),
            filterValue: .name("FlateDecode"),
            decodeParmsValue: parms,
            streamData: chosen,
            codecLabel: "Flate Gray",
            colorSpaceLabel: "DeviceGray",
            ssim: 1.0,
            targetDPI: targetDPI,
            strategyNote: note,
            isOriginal: false,
            dropSoftMask: false
        )
    }

    private static func encodeMonochrome1BitFlate(
        rgba: [UInt8],
        width: Int,
        height: Int,
        threshold: Int,
        targetDPI: Double? = nil
    ) -> PDFImageCandidate? {
        let rowBytes = (width + 7) / 8
        guard width > 0, height > 0, rgba.count >= width * height * 4 else { return nil }
        var packed = Data(count: rowBytes * height)
        packed.withUnsafeMutableBytes { dstRaw in
            let dst = dstRaw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                let rOff = y * rowBytes
                for x in 0..<width {
                    let o = (y * width + x) * 4
                    let lum = (Int(rgba[o]) * 77 + Int(rgba[o + 1]) * 150 + Int(rgba[o + 2]) * 29) >> 8
                    if lum >= threshold {
                        dst[rOff + (x >> 3)] |= UInt8(1 << (7 - (x & 7)))
                    }
                }
            }
        }
        guard let compressed = PDFStreamCodec.flateCompress(packed, level: Z_BEST_COMPRESSION) else { return nil }
        return PDFImageCandidate(
            width: width,
            height: height,
            bitsPerComponent: 1,
            colorSpaceValue: .name("DeviceGray"),
            filterValue: .name("FlateDecode"),
            decodeParmsValue: nil,
            streamData: compressed,
            codecLabel: "Flate 1-bit",
            colorSpaceLabel: "DeviceGray (1b)",
            ssim: 0.98,
            targetDPI: targetDPI,
            strategyNote: L("Monochrome 1 bit haute netteté (Flate-9)", "High-sharpness 1-bit monochrome (Flate-9)"),
            isOriginal: false,
            dropSoftMask: false
        )
    }

    private static func encodeRGBFlate(
        rgba: [UInt8],
        width: Int,
        height: Int,
        targetDPI: Double?,
        note: String
    ) -> PDFImageCandidate? {
        let count = width * height
        guard count > 0, rgba.count >= count * 4 else { return nil }
        var rgb = Data(count: count * 3)
        rgb.withUnsafeMutableBytes { dstRaw in
            let dst = dstRaw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let s = i * 4
                let d = i * 3
                dst[d] = rgba[s]
                dst[d + 1] = rgba[s + 1]
                dst[d + 2] = rgba[s + 2]
            }
        }

        let rawFlate = PDFStreamCodec.flateCompress(rgb, level: Z_BEST_COMPRESSION)
        let predBytes = PDFStreamCodec.applyPNGPredictor15(rgb, columns: width, colors: 3, bitsPerComponent: 8)
        let predFlate = PDFStreamCodec.flateCompress(predBytes, level: Z_BEST_COMPRESSION)

        let chosen: Data
        let parms: PDFValue?
        if let pf = predFlate, let rf = rawFlate, pf.count < rf.count {
            chosen = pf
            parms = .dict(["Predictor": .int(15), "Colors": .int(3), "BitsPerComponent": .int(8), "Columns": .int(Int64(width))])
        } else if let rf = rawFlate {
            chosen = rf
            parms = nil
        } else {
            return nil
        }

        return PDFImageCandidate(
            width: width,
            height: height,
            bitsPerComponent: 8,
            colorSpaceValue: .name("DeviceRGB"),
            filterValue: .name("FlateDecode"),
            decodeParmsValue: parms,
            streamData: chosen,
            codecLabel: "Flate RGB",
            colorSpaceLabel: "DeviceRGB",
            ssim: 1.0,
            targetDPI: targetDPI,
            strategyNote: note,
            isOriginal: false,
            dropSoftMask: false
        )
    }

    // MARK: - Helpers

    private static func expand1BitForSSIM(_ flateData: Data, width: Int, height: Int) -> [UInt8]? {
        guard let decoded = PDFStreamCodec.flateDecompress(flateData) else { return nil }
        let rowBytes = (width + 7) / 8
        guard decoded.count >= rowBytes * height else { return nil }
        var out = [UInt8](repeating: 255, count: width * height * 4)
        decoded.withUnsafeBytes { srcRaw in
            let src = srcRaw.bindMemory(to: UInt8.self)
            for y in 0..<height {
                let rOff = y * rowBytes
                for x in 0..<width {
                    let bit = (src[rOff + (x >> 3)] >> (7 - (x & 7))) & 1
                    let v: UInt8 = bit == 1 ? 255 : 0
                    let o = (y * width + x) * 4
                    out[o] = v; out[o + 1] = v; out[o + 2] = v; out[o + 3] = 255
                }
            }
        }
        return out
    }

    private static func withSSIM(_ c: PDFImageCandidate, ssim: Double) -> PDFImageCandidate {
        PDFImageCandidate(
            width: c.width,
            height: c.height,
            bitsPerComponent: c.bitsPerComponent,
            colorSpaceValue: c.colorSpaceValue,
            filterValue: c.filterValue,
            decodeParmsValue: c.decodeParmsValue,
            streamData: c.streamData,
            codecLabel: c.codecLabel,
            colorSpaceLabel: c.colorSpaceLabel,
            ssim: ssim,
            targetDPI: c.targetDPI,
            strategyNote: c.strategyNote,
            isOriginal: c.isOriginal,
            dropSoftMask: c.dropSoftMask
        )
    }

    /// Prunes a candidate pool to its strict Pareto frontier (sorted from highest SSIM / largest bytes to lowest SSIM / smallest bytes).
    private static func pruneToParetoFrontier(_ pool: [PDFImageCandidate]) -> [PDFImageCandidate] {
        // Sort by descending SSIM, then ascending byteCount for ties
        let sorted = pool.sorted { a, b in
            if abs(a.ssim - b.ssim) > 0.0005 { return a.ssim > b.ssim }
            return a.byteCount < b.byteCount
        }
        var frontier: [PDFImageCandidate] = []
        var minBytesSoFar = Int.max
        for cand in sorted {
            if cand.byteCount < minBytesSoFar {
                frontier.append(cand)
                minBytesSoFar = cand.byteCount
            }
        }
        return frontier
    }

    /// Applies an optimized `PDFImageCandidate` into an indirect image stream dictionary in `graph`.
    public static func applyCandidate(
        _ candidate: PDFImageCandidate,
        toObject objNum: Int,
        in graph: PDFObjectGraph
    ) {
        guard !candidate.isOriginal,
              case .stream(var dict, _) = graph.objects[objNum] else { return }

        dict["Width"] = .int(Int64(candidate.width))
        dict["Height"] = .int(Int64(candidate.height))
        dict["BitsPerComponent"] = .int(Int64(candidate.bitsPerComponent))
        dict["ColorSpace"] = candidate.colorSpaceValue
        if let filter = candidate.filterValue {
            dict["Filter"] = filter
        } else {
            dict.removeValue(forKey: "Filter")
        }
        if let parms = candidate.decodeParmsValue {
            dict["DecodeParms"] = parms
        } else {
            dict.removeValue(forKey: "DecodeParms")
        }
        dict.removeValue(forKey: "Decode")
        dict["Length"] = .int(Int64(candidate.streamData.count))
        graph.objects[objNum] = .stream(dict: dict, data: candidate.streamData)
    }
}
