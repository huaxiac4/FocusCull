import CryptoKit
import Foundation

// MARK: - 选片留废标记

public enum PickFlag: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case none
    case pick
    case reject

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: return "未标记"
        case .pick: return "留用"
        case .reject: return "剔除"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .none: return "flag"
        case .pick: return "flag.fill"
        case .reject: return "xmark"
        }
    }
}

// MARK: - 色标（对齐 Lightroom / Photo Mechanic 6-9 色标习惯）

public enum ColorLabel: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case none
    case red
    case yellow
    case green
    case blue
    case purple

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .none: return "无色标"
        case .red: return "红色"
        case .yellow: return "黄色"
        case .green: return "绿色"
        case .blue: return "蓝色"
        case .purple: return "紫色"
        }
    }

    /// 标准 XMP `xmp:Label` 字符串（无色标返回 nil）
    public var xmpLabel: String? {
        switch self {
        case .none: return nil
        case .red: return "Red"
        case .yellow: return "Yellow"
        case .green: return "Green"
        case .blue: return "Blue"
        case .purple: return "Purple"
        }
    }

    /// 键盘快捷键数字映射（6=红、7=黄、8=绿、9=蓝）
    public static func fromShortcutDigit(_ digit: Int) -> ColorLabel? {
        switch digit {
        case 6: return .red
        case 7: return .yellow
        case 8: return .green
        case 9: return .blue
        default: return nil
        }
    }
}

// MARK: - 单张照片选片标记

public struct CullMark: Codable, Hashable, Sendable {
    public var flag: PickFlag = .none
    public var rating: Int = 0
    public var color: ColorLabel = .none

    public static let unmarked = CullMark()

    public init(flag: PickFlag = .none, rating: Int = 0, color: ColorLabel = .none) {
        self.flag = flag
        self.rating = min(max(0, rating), 5)
        self.color = color
    }

    public var isEmpty: Bool {
        flag == .none && rating == 0 && color == .none
    }

    enum CodingKeys: String, CodingKey {
        case flag
        case rating
        case color
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.flag = try container.decodeIfPresent(PickFlag.self, forKey: .flag) ?? .none
        let rawRating = try container.decodeIfPresent(Int.self, forKey: .rating) ?? 0
        self.rating = min(max(0, rawRating), 5)
        self.color = try container.decodeIfPresent(ColorLabel.self, forKey: .color) ?? .none
    }
}

// MARK: - 连拍组模型

public struct BurstGroup: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    /// 按拍摄时间（或文件名序号）升序排列的组内照片 URL
    public let urls: [URL]
    /// 组内推荐最佳帧（按清晰度评分最高）
    public var bestURL: URL?

    public init(id: String, urls: [URL], bestURL: URL?) {
        self.id = id
        self.urls = urls
        self.bestURL = bestURL
    }

    public var count: Int { urls.count }
    public var isMultiFrame: Bool { urls.count > 1 }
    public var coverURL: URL? { bestURL ?? urls.first }

    public func index(of url: URL) -> Int? {
        let target = url.standardizedFileURL
        return urls.firstIndex { $0.standardizedFileURL == target }
    }
}

// MARK: - 收尾动作

public enum CullFinalizeAction: String, Codable, CaseIterable, Hashable, Sendable, Identifiable {
    case moveToRejectedFolder
    case moveToTrash
    case writeXMPOnly

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .moveToRejectedFolder: return "移到 _Rejected 子文件夹"
        case .moveToTrash: return "移到废纸篓"
        case .writeXMPOnly: return "仅写入 XMP 旁注"
        }
    }

    public var subtitle: String {
        switch self {
        case .moveToRejectedFolder:
            return "安全非破坏性隔离：将已标记剔除的照片（及同名伴随文件）移动到当前目录的 _Rejected 子文件夹"
        case .moveToTrash:
            return "将已标记剔除的照片（及同名伴随文件）移入系统废纸篓，需要时可从废纸篓找回"
        case .writeXMPOnly:
            return "不移动任何照片原文件，将星级、色标与剔除标记（Rating=-1）写入标准 .xmp 旁注文件"
        }
    }

    public var sfSymbol: String {
        switch self {
        case .moveToRejectedFolder: return "folder.badge.minus"
        case .moveToTrash: return "trash"
        case .writeXMPOnly: return "doc.badge.gearshape"
        }
    }
}

// MARK: - 按文件夹持久化标记存储（~/Library/Application Support/FocusCull/marks/<路径哈希>.json）

public struct FolderMarksSnapshot: Codable, Hashable, Sendable {
    public var folderPath: String
    public var updatedAt: Date
    public var marksByRelativePath: [String: CullMark]
    public var viewedRelativePaths: Set<String>

    public init(
        folderPath: String,
        updatedAt: Date = Date(),
        marksByRelativePath: [String: CullMark] = [:],
        viewedRelativePaths: Set<String> = []
    ) {
        self.folderPath = folderPath
        self.updatedAt = updatedAt
        self.marksByRelativePath = marksByRelativePath
        self.viewedRelativePaths = viewedRelativePaths
    }

    enum CodingKeys: String, CodingKey {
        case folderPath
        case updatedAt
        case marksByRelativePath
        case viewedRelativePaths
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.folderPath = try container.decodeIfPresent(String.self, forKey: .folderPath) ?? ""
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.marksByRelativePath = try container.decodeIfPresent([String: CullMark].self, forKey: .marksByRelativePath) ?? [:]
        self.viewedRelativePaths = try container.decodeIfPresent(Set<String>.self, forKey: .viewedRelativePaths) ?? []
    }
}

public enum CullMarksStore {
    /// 默认存储根目录：`~/Library/Application Support/FocusCull/marks`
    public static var defaultMarksDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return appSupport
            .appendingPathComponent("FocusCull", isDirectory: true)
            .appendingPathComponent("marks", isDirectory: true)
    }

    /// 计算文件夹路径的稳定 SHA-256 前缀哈希（32 位十六进制）
    public static func folderHash(for folderURL: URL) -> String {
        folderHash(forKey: folderURL.standardizedFileURL.path)
    }

    public static func folderHash(forKey key: String) -> String {
        let digest = SHA256.hash(data: Data(key.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// 返回指定文件夹对应的持久化 JSON 文件路径
    public static func storageFileURL(for folderURL: URL, baseDirectory: URL? = nil) -> URL {
        let dir = baseDirectory ?? defaultMarksDirectory
        let hash = folderHash(for: folderURL)
        return dir.appendingPathComponent("\(hash).json", isDirectory: false)
    }

    public static func relativeKey(for photoURL: URL, rootFolder: URL) -> String {
        let rootPath = rootFolder.standardizedFileURL.path
        let filePath = photoURL.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : (rootPath + "/")
        if filePath.hasPrefix(prefix) {
            return String(filePath.dropFirst(prefix.count))
        }
        return filePath
    }

    public static func resolveURL(for relativeKey: String, rootFolder: URL) -> URL {
        if relativeKey.hasPrefix("/") {
            return URL(fileURLWithPath: relativeKey).standardizedFileURL
        }
        return rootFolder.standardizedFileURL.appendingPathComponent(relativeKey).standardizedFileURL
    }

    /// 读取指定文件夹的已存标记与已看记录
    public static func load(
        for folderURL: URL,
        baseDirectory: URL? = nil
    ) -> (marks: [URL: CullMark], viewedURLs: Set<URL>) {
        let fileURL = storageFileURL(for: folderURL, baseDirectory: baseDirectory)
        guard let data = try? Data(contentsOf: fileURL) else {
            return ([:], [])
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let snapshot = try? decoder.decode(FolderMarksSnapshot.self, from: data) else {
            return ([:], [])
        }

        let root = folderURL.standardizedFileURL
        var loadedMarks: [URL: CullMark] = [:]
        loadedMarks.reserveCapacity(snapshot.marksByRelativePath.count)
        for (relKey, mark) in snapshot.marksByRelativePath where !mark.isEmpty {
            let resolved = resolveURL(for: relKey, rootFolder: root)
            loadedMarks[resolved] = mark
        }

        var loadedViewed = Set<URL>()
        loadedViewed.reserveCapacity(snapshot.viewedRelativePaths.count)
        for relKey in snapshot.viewedRelativePaths {
            loadedViewed.insert(resolveURL(for: relKey, rootFolder: root))
        }

        return (loadedMarks, loadedViewed)
    }

    /// 将当前文件夹的标记与已看记录原子写入磁盘
    @discardableResult
    public static func save(
        marks: [URL: CullMark],
        viewedURLs: Set<URL> = [],
        for folderURL: URL,
        baseDirectory: URL? = nil
    ) -> Bool {
        let dir = baseDirectory ?? defaultMarksDirectory
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return false
        }

        let root = folderURL.standardizedFileURL
        var relMarks: [String: CullMark] = [:]
        for (url, mark) in marks where !mark.isEmpty {
            relMarks[relativeKey(for: url, rootFolder: root)] = mark
        }

        var relViewed = Set<String>()
        for url in viewedURLs {
            relViewed.insert(relativeKey(for: url, rootFolder: root))
        }

        let fileURL = storageFileURL(for: root, baseDirectory: dir)
        if relMarks.isEmpty && relViewed.isEmpty {
            if fm.fileExists(atPath: fileURL.path) {
                try? fm.removeItem(at: fileURL)
            }
            return true
        }

        let snapshot = FolderMarksSnapshot(
            folderPath: root.path,
            updatedAt: Date(),
            marksByRelativePath: relMarks,
            viewedRelativePaths: relViewed
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(snapshot) else {
            return false
        }

        do {
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
