import Foundation
import ImageIO

// MARK: - 扫描结果

public struct PhotoScanResult: Sendable {
    public let urls: [URL]
    public let skippedCount: Int

    public init(urls: [URL], skippedCount: Int) {
        self.urls = urls
        self.skippedCount = skippedCount
    }
}

// MARK: - 照片扫描器

public enum PhotoScanner {
    /// 标准图片格式白名单
    public static let standardExtensions: Set<String> = [
        "jpg", "jpeg", "jpe",
        "heic", "heif", "hif",
        "png", "tif", "tiff", "webp", "bmp", "gif"
    ]

    /// 常见相机 RAW 格式白名单
    public static let rawExtensions: Set<String> = [
        "dng", "cr2", "cr3", "nef", "nrw", "arw", "srf", "sr2",
        "raf", "orf", "rw2", "pef", "srw", "raw", "3fr", "erf",
        "mef", "mos", "mrw", "x3f", "iiq", "rwl"
    ]

    public static let heifExtensions: Set<String> = ["hif", "heic", "heif"]
    public static let jpegExtensions: Set<String> = ["jpg", "jpeg", "jpe"]

    /// 所有白名单扩展名
    public static let supportedExtensions: Set<String> = standardExtensions.union(rawExtensions)

    /// 明确忽略的非图片常见扩展名，避免对视频/文档做 ImageIO 探测
    private static let ignoredExtensions: Set<String> = [
        "mov", "mp4", "m4v", "avi", "mkv", "mts", "m2ts",
        "mp3", "wav", "aac", "m4a", "flac",
        "txt", "md", "json", "xml", "xmp", "csv", "pdf", "doc", "docx",
        "zip", "tar", "gz", "dmg", "pkg", "app", "ds_store", "plist", "log",
        "lrcat", "lrdata", "cos", "cof", "aae", "thm"
    ]

    /// 判断 URL 所属的格式分类
    public static func formatKind(for url: URL) -> PhotoFormatKind {
        let ext = url.pathExtension.lowercased()
        if heifExtensions.contains(ext) {
            return .hifHeic
        }
        if jpegExtensions.contains(ext) {
            return .jpeg
        }
        if rawExtensions.contains(ext) {
            return .raw
        }
        return .otherStandard
    }

    /// 是否为 RAW 格式
    public static func isRAW(_ url: URL) -> Bool {
        rawExtensions.contains(url.pathExtension.lowercased())
    }

    /// 判断单个文件是否为支持的照片（扩展名白名单 + ImageIO 兜底）
    public static func isSupportedPhoto(at url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if supportedExtensions.contains(ext) {
            return true
        }
        if ignoredExtensions.contains(ext) {
            return false
        }
        // 对未知扩展名使用 ImageIO 读取文件头兜底，避免新相机格式被静默跳过
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return false
        }
        guard CGImageSourceGetType(source) != nil else {
            return false
        }
        return CGImageSourceGetCount(source) > 0
    }

    /// 扫描单个文件夹
    public static func scan(folder: URL, recursive: Bool = false) -> PhotoScanResult {
        scan(inputs: [folder], recursive: recursive)
    }

    /// 扫描混合输入（支持同时传入文件与文件夹，统一去重并自然排序）
    public static func scan(inputs: [URL], recursive: Bool = false) -> PhotoScanResult {
        let fileManager = FileManager.default
        var seen = Set<URL>()
        var collected: [URL] = []
        var skipped = 0

        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isHiddenKey, .isReadableKey]

        func handleFile(_ url: URL) {
            let standardized = url.standardizedFileURL
            if seen.contains(standardized) {
                return
            }
            if standardized.lastPathComponent.hasPrefix(".") {
                skipped += 1
                return
            }
            guard let values = try? standardized.resourceValues(forKeys: Set(keys)) else {
                skipped += 1
                return
            }
            if values.isHidden == true || values.isDirectory == true || values.isReadable == false {
                skipped += 1
                return
            }
            if isSupportedPhoto(at: standardized) {
                seen.insert(standardized)
                collected.append(standardized)
            } else {
                skipped += 1
            }
        }

        for input in inputs {
            let standardized = input.standardizedFileURL
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: standardized.path, isDirectory: &isDir) else {
                skipped += 1
                continue
            }

            if !isDir.boolValue {
                handleFile(standardized)
                continue
            }

            if recursive {
                let options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles, .skipsPackageDescendants]
                guard let enumerator = fileManager.enumerator(
                    at: standardized,
                    includingPropertiesForKeys: keys,
                    options: options
                ) else {
                    continue
                }
                for case let childURL as URL in enumerator {
                    let values = try? childURL.resourceValues(forKeys: [.isDirectoryKey, .isHiddenKey])
                    if values?.isDirectory == true {
                        continue
                    }
                    handleFile(childURL)
                }
            } else {
                let options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles]
                guard let children = try? fileManager.contentsOfDirectory(
                    at: standardized,
                    includingPropertiesForKeys: keys,
                    options: options
                ) else {
                    continue
                }
                for childURL in children {
                    let values = try? childURL.resourceValues(forKeys: [.isDirectoryKey])
                    if values?.isDirectory == true {
                        continue
                    }
                    handleFile(childURL)
                }
            }
        }

        // 按文件名自然排序，若文件名相同则按完整路径排序
        collected.sort { lhs, rhs in
            let nameOrder = lhs.lastPathComponent.localizedStandardCompare(rhs.lastPathComponent)
            if nameOrder != .orderedSame {
                return nameOrder == .orderedAscending
            }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }

        return PhotoScanResult(urls: collected, skippedCount: skipped)
    }
}
