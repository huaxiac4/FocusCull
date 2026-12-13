import CoreGraphics
import Foundation
import ImageIO

// MARK: - 解码结果（共享给清晰度分析与 Vision 主体识别）

public struct DecodedPhoto: @unchecked Sendable {
    public let cgImage: CGImage
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let captureDate: Date?
    public let fileSize: Int64
}

// MARK: - 详细 EXIF 分组（供大图预览右侧面板使用）

public struct ExifField: Identifiable, Hashable, Sendable {
    public let id: String
    public let label: String
    public let value: String

    public init(label: String, value: String) {
        self.id = "\(label)::\(value)"
        self.label = label
        self.value = value
    }
}

public struct ExifSection: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let fields: [ExifField]

    public init(title: String, fields: [ExifField]) {
        self.id = title
        self.title = title
        self.fields = fields
    }
}

// MARK: - 图像解码器

public enum ImageDecoder {
    public enum DecodeError: LocalizedError, Sendable {
        case cannotOpenSource
        case cannotDecodeImage

        public var errorDescription: String? {
            switch self {
            case .cannotOpenSource:
                return "无法打开图像文件"
            case .cannotDecodeImage:
                return "无法解码图像像素数据"
            }
        }
    }

    private static let exifDateFormats: [String] = [
        "yyyy:MM:dd HH:mm:ss",
        "yyyy-MM-dd HH:mm:ss",
        "yyyy:MM:dd HH:mm:ss.SSS"
    ]

    /// 解码用于分析的缩放图像（处理 EXIF 旋转，RAW 优先内嵌预览、过小时回退全图生成）
    public static func decodeForAnalysis(url: URL, maxPixel: Int) throws -> DecodedPhoto {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
            throw DecodeError.cannotOpenSource
        }

        let properties = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        let (origWidth, origHeight) = extractOrientedPixelDimensions(from: properties)
        let captureDate = extractCaptureDate(from: properties)
        let fileSize = extractFileSize(url: url)

        let isRaw = PhotoScanner.isRAW(url)
        var decodedImage: CGImage?

        if isRaw {
            // RAW 优先尝试内嵌预览图，速度更快
            let embeddedOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let candidate = CGImageSourceCreateThumbnailAtIndex(source, 0, embeddedOptions as CFDictionary) {
                let candidateMax = max(candidate.width, candidate.height)
                let minAcceptable = min(Int(Double(maxPixel) * 0.6), 512)
                if candidateMax >= minAcceptable {
                    decodedImage = candidate
                }
            }
        }

        if decodedImage == nil {
            let fullOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                kCGImageSourceShouldCacheImmediately: true
            ]
            decodedImage = CGImageSourceCreateThumbnailAtIndex(source, 0, fullOptions as CFDictionary)
        }

        // 最后兜底：直接解码主图，并按 EXIF Orientation 矫正到正立朝向
        if decodedImage == nil {
            if let fallback = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                let orientation = extractOrientation(from: properties)
                decodedImage = applyOrientationIfNeeded(fallback, orientation: orientation)
            }
        }

        guard let cgImage = decodedImage else {
            throw DecodeError.cannotDecodeImage
        }

        let finalWidth = origWidth > 0 ? origWidth : cgImage.width
        let finalHeight = origHeight > 0 ? origHeight : cgImage.height

        return DecodedPhoto(
            cgImage: cgImage,
            pixelWidth: finalWidth,
            pixelHeight: finalHeight,
            captureDate: captureDate,
            fileSize: fileSize
        )
    }

    /// 将 CGImage 转换为 8-bit 线性灰度像素缓冲（兼容 10-bit HIF / Display P3 / HDR）
    public static func makeGrayscaleBuffer(from image: CGImage) -> (pixels: [UInt8], width: Int, height: Int)? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        var pixels = [UInt8](repeating: 0, count: width * height)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue)

        let success = pixels.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let baseAddress = rawPtr.baseAddress else { return false }
            guard let context = CGContext(
                data: baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        guard success else { return nil }
        return (pixels, width, height)
    }

    /// 读取完整 EXIF / TIFF / GPS / IPTC 分组，用于大图预览右侧面板
    public static func readExifSections(url: URL, includeFull: Bool = true) -> [ExifSection] {
        var sections: [ExifSection] = []

        // 1. 文件信息
        let fileSize = extractFileSize(url: url)
        var fileFields: [ExifField] = [
            ExifField(label: "文件名", value: url.lastPathComponent),
            ExifField(label: "格式", value: url.pathExtension.uppercased()),
            ExifField(label: "文件大小", value: ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file))
        ]

        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            sections.append(ExifSection(title: "文件", fields: fileFields))
            return sections
        }

        let (w, h) = extractOrientedPixelDimensions(from: props)
        if w > 0, h > 0 {
            let mp = Double(w * h) / 1_000_000.0
            fileFields.append(ExifField(label: "分辨率", value: "\(w) × \(h)（\(String(format: "%.1f", mp)) MP）"))
        }
        if let profile = props[kCGImagePropertyProfileName] as? String {
            fileFields.append(ExifField(label: "色彩配置", value: profile))
        }
        if let depth = props[kCGImagePropertyDepth] as? Int {
            fileFields.append(ExifField(label: "位深", value: "\(depth)-bit"))
        }
        sections.append(ExifSection(title: "文件", fields: fileFields))

        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let exifAux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any] ?? [:]
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]
        let iptc = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] ?? [:]

        // 2. 相机
        var cameraFields: [ExifField] = []
        if let make = tiff[kCGImagePropertyTIFFMake] as? String {
            cameraFields.append(ExifField(label: "制造商", value: make.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if let model = tiff[kCGImagePropertyTIFFModel] as? String {
            cameraFields.append(ExifField(label: "机身型号", value: model.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if includeFull, let software = tiff[kCGImagePropertyTIFFSoftware] as? String {
            cameraFields.append(ExifField(label: "固件/软件", value: software.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if let dateStr = (exif[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (tiff[kCGImagePropertyTIFFDateTime] as? String) {
            cameraFields.append(ExifField(label: "拍摄时间", value: dateStr))
        }
        if !cameraFields.isEmpty {
            sections.append(ExifSection(title: "相机", fields: cameraFields))
        }

        // 3. 镜头
        var lensFields: [ExifField] = []
        if let lensModel = (exif[kCGImagePropertyExifLensModel] as? String)
            ?? (exifAux[kCGImagePropertyExifAuxLensModel] as? String) {
            lensFields.append(ExifField(label: "镜头型号", value: lensModel.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        if let focal = exif[kCGImagePropertyExifFocalLength] as? Double {
            lensFields.append(ExifField(label: "焦距", value: String(format: "%.0f mm", focal)))
        }
        if let focal35 = exif[kCGImagePropertyExifFocalLenIn35mmFilm] as? Double {
            lensFields.append(ExifField(label: "等效 35mm", value: String(format: "%.0f mm", focal35)))
        }
        if !lensFields.isEmpty {
            sections.append(ExifSection(title: "镜头", fields: lensFields))
        }

        // 4. 曝光
        var exposureFields: [ExifField] = []
        if let fNumber = exif[kCGImagePropertyExifFNumber] as? Double {
            exposureFields.append(ExifField(label: "光圈", value: String(format: "f/%.1f", fNumber)))
        }
        if let exposureTime = exif[kCGImagePropertyExifExposureTime] as? Double, exposureTime > 0 {
            let formatted = exposureTime < 1.0
                ? "1/\(Int(round(1.0 / exposureTime))) s"
                : String(format: "%.2f s", exposureTime)
            exposureFields.append(ExifField(label: "快门速度", value: formatted))
        }
        if let isos = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int], let iso = isos.first {
            exposureFields.append(ExifField(label: "ISO", value: "\(iso)"))
        }
        if let bias = exif[kCGImagePropertyExifExposureBiasValue] as? Double {
            exposureFields.append(ExifField(label: "曝光补偿", value: String(format: "%+.1f EV", bias)))
        }
        if includeFull, let metering = exif[kCGImagePropertyExifMeteringMode] as? Int {
            exposureFields.append(ExifField(label: "测光模式", value: meteringModeName(metering)))
        }
        if includeFull, let wb = exif[kCGImagePropertyExifWhiteBalance] as? Int {
            exposureFields.append(ExifField(label: "白平衡", value: wb == 0 ? "自动" : "手动"))
        }
        if !exposureFields.isEmpty {
            sections.append(ExifSection(title: "曝光", fields: exposureFields))
        }

        // 5. GPS
        if includeFull, !gps.isEmpty {
            var gpsFields: [ExifField] = []
            if let lat = gps[kCGImagePropertyGPSLatitude] as? Double {
                let ref = (gps[kCGImagePropertyGPSLatitudeRef] as? String) ?? "N"
                gpsFields.append(ExifField(label: "纬度", value: String(format: "%.5f° %@", lat, ref)))
            }
            if let lon = gps[kCGImagePropertyGPSLongitude] as? Double {
                let ref = (gps[kCGImagePropertyGPSLongitudeRef] as? String) ?? "E"
                gpsFields.append(ExifField(label: "经度", value: String(format: "%.5f° %@", lon, ref)))
            }
            if let alt = gps[kCGImagePropertyGPSAltitude] as? Double {
                gpsFields.append(ExifField(label: "海拔", value: String(format: "%.1f m", alt)))
            }
            if !gpsFields.isEmpty {
                sections.append(ExifSection(title: "GPS", fields: gpsFields))
            }
        }

        // 6. IPTC
        if includeFull, !iptc.isEmpty {
            var iptcFields: [ExifField] = []
            if let caption = iptc[kCGImagePropertyIPTCCaptionAbstract] as? String, !caption.isEmpty {
                iptcFields.append(ExifField(label: "说明", value: caption))
            }
            if let keywords = iptc[kCGImagePropertyIPTCKeywords] as? [String], !keywords.isEmpty {
                iptcFields.append(ExifField(label: "关键词", value: keywords.joined(separator: ", ")))
            }
            if let credit = iptc[kCGImagePropertyIPTCCredit] as? String, !credit.isEmpty {
                iptcFields.append(ExifField(label: "作者/署名", value: credit))
            }
            if let copyright = iptc[kCGImagePropertyIPTCCopyrightNotice] as? String, !copyright.isEmpty {
                iptcFields.append(ExifField(label: "版权", value: copyright))
            }
            if !iptcFields.isEmpty {
                sections.append(ExifSection(title: "IPTC", fields: iptcFields))
            }
        }

        return sections
    }

    // MARK: - 内部辅助

    private static func extractOrientation(from properties: [CFString: Any]) -> Int {
        if let raw = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue,
           (1...8).contains(raw) {
            return raw
        }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let raw = (tiff[kCGImagePropertyTIFFOrientation] as? NSNumber)?.intValue,
           (1...8).contains(raw) {
            return raw
        }
        return 1
    }

    private static func extractOrientedPixelDimensions(from properties: [CFString: Any]) -> (Int, Int) {
        let rawW = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let rawH = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = extractOrientation(from: properties)
        // 5, 6, 7, 8 表示旋转 90°/270°，宽高互换
        if (5...8).contains(orientation) {
            return (rawH, rawW)
        }
        return (rawW, rawH)
    }

    /// 兜底解码主图时矫正 EXIF Orientation (1~8)，确保返回正立朝向（.up）
    private static func applyOrientationIfNeeded(_ image: CGImage, orientation: Int) -> CGImage {
        guard (2...8).contains(orientation) else { return image }
        let srcW = image.width
        let srcH = image.height
        let swapAxes = (5...8).contains(orientation)
        let dstW = swapAxes ? srcH : srcW
        let dstH = swapAxes ? srcW : srcH
        guard dstW > 0, dstH > 0 else { return image }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: dstW,
            height: dstH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return image
        }

        let w = CGFloat(dstW)
        let h = CGFloat(dstH)
        var transform = CGAffineTransform.identity
        switch orientation {
        case 2: // 水平翻转
            transform = transform.translatedBy(x: w, y: 0).scaledBy(x: -1, y: 1)
        case 3: // 旋转 180°
            transform = transform.translatedBy(x: w, y: h).rotated(by: .pi)
        case 4: // 垂直翻转
            transform = transform.translatedBy(x: 0, y: h).scaledBy(x: 1, y: -1)
        case 5: // 水平翻转 + 逆时针 90°
            transform = transform.translatedBy(x: w, y: h).rotated(by: -.pi / 2).scaledBy(x: -1, y: 1)
        case 6: // 顺时针 90° (right)
            transform = transform.translatedBy(x: 0, y: h).rotated(by: -.pi / 2)
        case 7: // 水平翻转 + 顺时针 90°
            transform = transform.rotated(by: .pi / 2).scaledBy(x: -1, y: 1)
        case 8: // 逆时针 90° (left)
            transform = transform.translatedBy(x: w, y: 0).rotated(by: .pi / 2)
        default:
            break
        }

        ctx.concatenate(transform)
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(srcW), height: CGFloat(srcH)))
        return ctx.makeImage() ?? image
    }

    private static func extractCaptureDate(from properties: [CFString: Any]) -> Date? {
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let dateStr = (exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? (exif?[kCGImagePropertyExifDateTimeDigitized] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime] as? String)
        guard let dateStr else { return nil }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in exifDateFormats {
            formatter.dateFormat = format
            if let date = formatter.date(from: dateStr) {
                // 解析 EXIF 2.31 亚秒字段（如 SubsecTimeOriginal = "300" -> +0.3s），支持 10-30fps 高速连拍精确排序
                let subsecRaw = (exif?[kCGImagePropertyExifSubsecTimeOriginal] as? String)
                    ?? (exif?[kCGImagePropertyExifSubsecTimeDigitized] as? String)
                if let sub = subsecRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !sub.isEmpty,
                   let frac = Double("0." + sub),
                   frac >= 0, frac < 1.0 {
                    return date.addingTimeInterval(frac)
                }
                return date
            }
        }
        return nil
    }

    private static func extractFileSize(url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private static func meteringModeName(_ mode: Int) -> String {
        switch mode {
        case 1: return "平均测光"
        case 2: return "中央重点测光"
        case 3: return "点测光"
        case 4: return "多点测光"
        case 5: return "评价/矩阵测光"
        case 6: return "局部测光"
        default: return "其他 (\(mode))"
        }
    }
}
