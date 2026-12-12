import Foundation

// MARK: - Optimization Presets & Options

public enum PDFOptimizationPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case lossless
    case balanced
    case web
    case targetSize
    case custom

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .lossless: return L("Sans perte", "Lossless")
        case .balanced: return L("Équilibré · Diffusion", "Balanced · Print & Share")
        case .web: return L("Léger · Mail & Web", "Light · Mail & Web")
        case .targetSize: return L("Taille cible", "Target Size")
        case .custom: return L("Personnalisé", "Custom")
        }
    }

    public var detail: String {
        switch self {
        case .lossless:
            return L(
                "0 % de perte : nettoie les données privées (Illustrator/Photoshop), doublons, profils ICC et recompresse en Flate-9.",
                "0% loss: strips private app data (Illustrator/Photoshop), duplicates, ICC profiles, and recompresses with Flate-9."
            )
        case .balanced:
            return L(
                "Qualité diffusion/impression : 240 DPI max, SSIM ≥ 0,98, schémas/captures sans perte, CMYK préservé.",
                "Print/share quality: 240 DPI max, SSIM ≥ 0.98, lossless diagrams/screenshots, CMYK preserved."
            )
        case .web:
            return L(
                "Idéal pour mail et web : 150 DPI max, SSIM ≥ 0,95, conversion sRGB, textes et plans nets.",
                "Ideal for email & web: 150 DPI max, SSIM ≥ 0.95, sRGB conversion, crisp text and plans."
            )
        case .targetSize:
            return L(
                "Allocation perceptuelle optimale par image (Lagrange / SSIM) pour atteindre le poids souhaité.",
                "Optimal perceptual bit allocation per image (Lagrange / SSIM) to hit the target file size."
            )
        case .custom:
            return L(
                "Réglages fins par catégorie d'image et options structurelles avancées.",
                "Fine-grained settings per image category and advanced structural options."
            )
        }
    }
}

public enum PDFImageClass: String, CaseIterable, Codable, Sendable {
    case photo
    case graphic
    case monochromeScan
    case grayscalePhoto
    case softMask

    public var label: String {
        switch self {
        case .photo: return L("Photo", "Photo")
        case .graphic: return L("Graphique / Capture", "Graphic / Screenshot")
        case .monochromeScan: return L("Scan N&B / Plan", "B&W Scan / Plan")
        case .grayscalePhoto: return L("Niveaux de gris", "Grayscale")
        case .softMask: return L("Masque Alpha", "Alpha Mask")
        }
    }
}

public struct PDFOptimizationOptions: Equatable, Codable, Sendable {
    public var preset: PDFOptimizationPreset

    // Structural (lossless)
    public var stripPrivateAppData: Bool
    public var stripThumbnails: Bool
    public var stripMetadata: Bool
    public var deduplicateStreams: Bool
    public var recompressContentStreams: Bool
    public var useObjectStreams: Bool

    // Image strategy
    public var optimizeImages: Bool
    public var photoMaxDPI: Double
    public var photoJPEGQuality: Double          // 0.30 ... 0.96
    public var photoTargetSSIM: Double           // 0.88 ... 0.995
    public var graphicMaxDPI: Double
    public var preserveGraphicsLossless: Bool    // Indexed/Flate instead of JPEG
    public var monochromeMaxDPI: Double
    public var allowMonochrome1Bit: Bool
    public var convertFakeRGBToGray: Bool
    public var convertCMYKToSRGB: Bool
    public var optimizeSoftMasks: Bool
    public var clipCropMaskedImages: Bool        // Expert option (default false in V1)

    // Target size solver
    public var targetSizeBytes: Int?

    public init(
        preset: PDFOptimizationPreset = .balanced,
        stripPrivateAppData: Bool = true,
        stripThumbnails: Bool = true,
        stripMetadata: Bool = false,
        deduplicateStreams: Bool = true,
        recompressContentStreams: Bool = true,
        useObjectStreams: Bool = true,
        optimizeImages: Bool = true,
        photoMaxDPI: Double = 240,
        photoJPEGQuality: Double = 0.86,
        photoTargetSSIM: Double = 0.98,
        graphicMaxDPI: Double = 300,
        preserveGraphicsLossless: Bool = true,
        monochromeMaxDPI: Double = 300,
        allowMonochrome1Bit: Bool = true,
        convertFakeRGBToGray: Bool = true,
        convertCMYKToSRGB: Bool = false,
        optimizeSoftMasks: Bool = true,
        clipCropMaskedImages: Bool = false,
        targetSizeBytes: Int? = nil
    ) {
        self.preset = preset
        self.stripPrivateAppData = stripPrivateAppData
        self.stripThumbnails = stripThumbnails
        self.stripMetadata = stripMetadata
        self.deduplicateStreams = deduplicateStreams
        self.recompressContentStreams = recompressContentStreams
        self.useObjectStreams = useObjectStreams
        self.optimizeImages = optimizeImages
        self.photoMaxDPI = photoMaxDPI
        self.photoJPEGQuality = photoJPEGQuality
        self.photoTargetSSIM = photoTargetSSIM
        self.graphicMaxDPI = graphicMaxDPI
        self.preserveGraphicsLossless = preserveGraphicsLossless
        self.monochromeMaxDPI = monochromeMaxDPI
        self.allowMonochrome1Bit = allowMonochrome1Bit
        self.convertFakeRGBToGray = convertFakeRGBToGray
        self.convertCMYKToSRGB = convertCMYKToSRGB
        self.optimizeSoftMasks = optimizeSoftMasks
        self.clipCropMaskedImages = clipCropMaskedImages
        self.targetSizeBytes = targetSizeBytes
    }

    public static func forPreset(_ preset: PDFOptimizationPreset, targetSizeBytes: Int? = nil) -> PDFOptimizationOptions {
        switch preset {
        case .lossless:
            return PDFOptimizationOptions(
                preset: .lossless,
                stripPrivateAppData: true,
                stripThumbnails: true,
                stripMetadata: false,
                deduplicateStreams: true,
                recompressContentStreams: true,
                useObjectStreams: true,
                optimizeImages: true,
                photoMaxDPI: 100_000,
                photoJPEGQuality: 1.0,
                photoTargetSSIM: 1.0,
                graphicMaxDPI: 100_000,
                preserveGraphicsLossless: true,
                monochromeMaxDPI: 100_000,
                allowMonochrome1Bit: false,
                convertFakeRGBToGray: true,
                convertCMYKToSRGB: false,
                optimizeSoftMasks: true,
                clipCropMaskedImages: false,
                targetSizeBytes: nil
            )
        case .balanced:
            return PDFOptimizationOptions(
                preset: .balanced,
                stripPrivateAppData: true,
                stripThumbnails: true,
                stripMetadata: false,
                deduplicateStreams: true,
                recompressContentStreams: true,
                useObjectStreams: true,
                optimizeImages: true,
                photoMaxDPI: 240,
                photoJPEGQuality: 0.86,
                photoTargetSSIM: 0.98,
                graphicMaxDPI: 300,
                preserveGraphicsLossless: true,
                monochromeMaxDPI: 300,
                allowMonochrome1Bit: true,
                convertFakeRGBToGray: true,
                convertCMYKToSRGB: false,
                optimizeSoftMasks: true,
                clipCropMaskedImages: false,
                targetSizeBytes: nil
            )
        case .web:
            return PDFOptimizationOptions(
                preset: .web,
                stripPrivateAppData: true,
                stripThumbnails: true,
                stripMetadata: true,
                deduplicateStreams: true,
                recompressContentStreams: true,
                useObjectStreams: true,
                optimizeImages: true,
                photoMaxDPI: 150,
                photoJPEGQuality: 0.78,
                photoTargetSSIM: 0.955,
                graphicMaxDPI: 200,
                preserveGraphicsLossless: true,
                monochromeMaxDPI: 240,
                allowMonochrome1Bit: true,
                convertFakeRGBToGray: true,
                convertCMYKToSRGB: true,
                optimizeSoftMasks: true,
                clipCropMaskedImages: false,
                targetSizeBytes: nil
            )
        case .targetSize:
            return PDFOptimizationOptions(
                preset: .targetSize,
                stripPrivateAppData: true,
                stripThumbnails: true,
                stripMetadata: true,
                deduplicateStreams: true,
                recompressContentStreams: true,
                useObjectStreams: true,
                optimizeImages: true,
                photoMaxDPI: 220,
                photoJPEGQuality: 0.82,
                photoTargetSSIM: 0.96,
                graphicMaxDPI: 240,
                preserveGraphicsLossless: true,
                monochromeMaxDPI: 260,
                allowMonochrome1Bit: true,
                convertFakeRGBToGray: true,
                convertCMYKToSRGB: true,
                optimizeSoftMasks: true,
                clipCropMaskedImages: false,
                targetSizeBytes: targetSizeBytes ?? (5 * 1024 * 1024)
            )
        case .custom:
            return PDFOptimizationOptions(preset: .custom, targetSizeBytes: targetSizeBytes)
        }
    }
}

// MARK: - Size Breakdown & Audit Reports

public struct PDFSizeBreakdown: Equatable, Codable, Sendable {
    public var imagesBytes: Int
    public var fontsBytes: Int
    public var contentStreamsBytes: Int
    public var privateAppDataBytes: Int
    public var iccAndColorBytes: Int
    public var metadataAndThumbsBytes: Int
    public var structureOverheadBytes: Int

    public init(
        imagesBytes: Int = 0,
        fontsBytes: Int = 0,
        contentStreamsBytes: Int = 0,
        privateAppDataBytes: Int = 0,
        iccAndColorBytes: Int = 0,
        metadataAndThumbsBytes: Int = 0,
        structureOverheadBytes: Int = 0
    ) {
        self.imagesBytes = imagesBytes
        self.fontsBytes = fontsBytes
        self.contentStreamsBytes = contentStreamsBytes
        self.privateAppDataBytes = privateAppDataBytes
        self.iccAndColorBytes = iccAndColorBytes
        self.metadataAndThumbsBytes = metadataAndThumbsBytes
        self.structureOverheadBytes = structureOverheadBytes
    }

    public var totalBytes: Int {
        imagesBytes + fontsBytes + contentStreamsBytes + privateAppDataBytes
            + iccAndColorBytes + metadataAndThumbsBytes + structureOverheadBytes
    }
}

public struct PDFImageReport: Identifiable, Equatable, Codable, Sendable {
    public let id: Int                      // PDF object number
    public var pageIndices: [Int]           // 1-based pages where displayed
    public var imageClass: PDFImageClass
    public var originalWidth: Int
    public var originalHeight: Int
    public var optimizedWidth: Int
    public var optimizedHeight: Int
    public var effectiveDPI: Double?
    public var targetDPI: Double?
    public var visualAreaPt2: Double        // Max displayed area in pt²
    public var originalBytes: Int
    public var optimizedBytes: Int
    public var originalCodec: String
    public var optimizedCodec: String
    public var colorSpaceBefore: String
    public var colorSpaceAfter: String
    public var ssim: Double                 // 1.0 = lossless / identical
    public var strategyNote: String

    public init(
        id: Int,
        pageIndices: [Int],
        imageClass: PDFImageClass,
        originalWidth: Int,
        originalHeight: Int,
        optimizedWidth: Int,
        optimizedHeight: Int,
        effectiveDPI: Double?,
        targetDPI: Double?,
        visualAreaPt2: Double,
        originalBytes: Int,
        optimizedBytes: Int,
        originalCodec: String,
        optimizedCodec: String,
        colorSpaceBefore: String,
        colorSpaceAfter: String,
        ssim: Double,
        strategyNote: String
    ) {
        self.id = id
        self.pageIndices = pageIndices
        self.imageClass = imageClass
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
        self.optimizedWidth = optimizedWidth
        self.optimizedHeight = optimizedHeight
        self.effectiveDPI = effectiveDPI
        self.targetDPI = targetDPI
        self.visualAreaPt2 = visualAreaPt2
        self.originalBytes = originalBytes
        self.optimizedBytes = optimizedBytes
        self.originalCodec = originalCodec
        self.optimizedCodec = optimizedCodec
        self.colorSpaceBefore = colorSpaceBefore
        self.colorSpaceAfter = colorSpaceAfter
        self.ssim = ssim
        self.strategyNote = strategyNote
    }

    public var savedBytes: Int { max(0, originalBytes - optimizedBytes) }
    public var savingsPercent: Double {
        guard originalBytes > 0 else { return 0 }
        return Double(originalBytes - optimizedBytes) / Double(originalBytes) * 100.0
    }
}

public struct PDFOptimizationReport: Equatable, Codable, Sendable {
    public var pageCount: Int
    public var originalBytes: Int
    public var optimizedBytes: Int
    public var breakdownBefore: PDFSizeBreakdown
    public var breakdownAfter: PDFSizeBreakdown
    public var imageReports: [PDFImageReport]
    public var deduplicatedObjectsCount: Int
    public var strippedPrivateDataCount: Int
    public var orphanObjectsRemovedCount: Int
    public var averageSSIM: Double
    public var minSSIM: Double
    public var targetSizeBytes: Int?
    public var targetSizeAchieved: Bool
    public var warningMessage: String?
    public var elapsedSeconds: Double

    public var savedBytes: Int { max(0, originalBytes - optimizedBytes) }
    public var savingsPercent: Double {
        guard originalBytes > 0 else { return 0 }
        return Double(originalBytes - optimizedBytes) / Double(originalBytes) * 100.0
    }

    public static func formatByteCount(_ bytes: Int) -> String {
        let b = Double(max(0, bytes))
        if b < 1024 {
            return "\(bytes) o"
        } else if b < 1024 * 1024 {
            return String(format: "%.1f Ko", b / 1024.0)
        } else {
            return String(format: "%.2f Mo", b / (1024.0 * 1024.0))
        }
    }
}

public struct PDFOptimizationResult: Sendable {
    public let data: Data
    public let report: PDFOptimizationReport
    public let previewPairs: [Int: (originalPNG: Data, optimizedPNG: Data)]

    public init(
        data: Data,
        report: PDFOptimizationReport,
        previewPairs: [Int: (originalPNG: Data, optimizedPNG: Data)] = [:]
    ) {
        self.data = data
        self.report = report
        self.previewPairs = previewPairs
    }
}

public enum PDFOptimizerError: LocalizedError, Sendable {
    case invalidPDF
    case encryptedPDF
    case emptyDocument
    case writeFailed

    public var errorDescription: String? {
        switch self {
        case .invalidPDF:
            return L("Fichier PDF invalide ou illisible.", "Invalid or unreadable PDF file.")
        case .encryptedPDF:
            return L("Ce PDF est chiffré et ne peut pas être optimisé directement.", "This PDF is encrypted and cannot be optimized directly.")
        case .emptyDocument:
            return L("Le document PDF ne contient aucune page.", "The PDF document contains no pages.")
        case .writeFailed:
            return L("Impossible de sérialiser le fichier PDF optimisé.", "Failed to serialize optimized PDF file.")
        }
    }
}
