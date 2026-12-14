import Foundation

/// `library.json` 的数据契约 —— 抽取层与渲染层之间唯一的接口。
///
/// 契约由 `docs/data-contract.md` 定义，渲染器只消费这份结构。
/// 所有日期都以 `yyyy-MM-dd` 字符串输出，避免 JSON 消费者在时区上踩坑
/// （Core Data 存的是 2001 纪元的 UTC 秒数）。
struct Library: Codable {
    var version = 1
    var generatedAt: String
    var source = "Apple Books (BKLibrary)"
    var stats: Stats
    var domains: [Domain]
    var books: [Book]

    struct Stats: Codable {
        var total: Int
        var finished: Int
        var reading: Int
        var unread: Int
        var highlights: Int
    }

    struct Domain: Codable {
        var id: String
        var name: String
        var bookCount: Int
        var finishedCount: Int
        var readingCount: Int
        var highlights: Int
    }

    struct Book: Codable {
        var assetId: String
        var title: String
        var author: String?
        var domainId: String
        /// 0..1；`nil` 表示 Apple Books 没有记录进度（不是「0%」）
        var progress: Double?
        var isFinished: Bool
        var finishedAt: String?
        var lastEngagedAt: String?
        var pageCount: Int?
        var rating: Int
        var highlightCount: Int
        var language: String?
        /// 这本书来自哪个库：`apple` / `weread` / `both`（合并时同名书两端都有）。
        /// 渲染层用它做「按来源筛选」；只有一个来源时不该显示那组筛选。
        var source: String?
        /// **分类路径**（根 → 叶的名字，如 `["商业与经济", "投资理财"]`）。
        /// 由 `--taxonomy` 注入；没有就是 `null`，渲染层退回按 `domainId` 的单层分类。
        /// 路径的深度不固定 —— 渲染层不认识「一级/二级」，只认「有没有更深一层」。
        var path: [String]?

        // 以下字段是抽取层的诊断信息，渲染器可以忽略。
        /// Apple 原始 genre 字符串，领域归类前的原值
        var genre: String?
        /// ZCONTENTTYPE 原值，用于排查「这条到底是什么东西」
        var contentType: Int?

        enum CodingKeys: String, CodingKey {
            case assetId, title, author, domainId, progress, isFinished
            case finishedAt, lastEngagedAt, pageCount, rating, highlightCount
            case language, source, path, genre, contentType
        }

        /// 手写 `encode` 而不用编译器合成的那份。
        ///
        /// 合成的实现会对 Optional 调用 `encodeIfPresent`，**为 nil 时整个键消失**。
        /// 那样契约里就同时存在「键不存在」和「键是 null」两种表示同一件事的形态，
        /// 消费端必须写 `b.finishedAt === undefined || b.finishedAt === null`，
        /// 而且 JSON 的 diff 会在字段从有到无时产生噪音。
        /// 这里显式编码，让 `null` 是唯一且明确的「无值」表示。
        func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(assetId, forKey: .assetId)
            try c.encode(title, forKey: .title)
            try c.encode(author, forKey: .author)
            try c.encode(domainId, forKey: .domainId)
            try c.encode(progress, forKey: .progress)
            try c.encode(isFinished, forKey: .isFinished)
            try c.encode(finishedAt, forKey: .finishedAt)
            try c.encode(lastEngagedAt, forKey: .lastEngagedAt)
            try c.encode(pageCount, forKey: .pageCount)
            try c.encode(rating, forKey: .rating)
            try c.encode(highlightCount, forKey: .highlightCount)
            try c.encode(language, forKey: .language)
            try c.encode(source, forKey: .source)
            try c.encode(path, forKey: .path)
            try c.encode(genre, forKey: .genre)
            try c.encode(contentType, forKey: .contentType)
        }
    }
}

/// 一本书的原始抽取结果，领域归类之前的状态。
struct BookRecord {
    var assetId: String
    var title: String
    var author: String?
    var genre: String?
    var language: String?
    var pageCount: Int?
    var readingProgress: Double?
    var isFinished: Bool
    var dateFinished: Date?
    var lastEngagedAt: Date?
    var rating: Int
    var highlightCount: Int
    var contentType: Int?
    /// 抽取来源，见 `Library.Book.source`。
    var source: String?
    /// 分类路径，见 `Library.Book.path`。
    var path: [String]?
}

/// Core Data 从 2001-01-01 起算秒数，与 Unix 纪元相差 978307200 秒。
enum CoreDataEpoch {
    static let offset: TimeInterval = 978_307_200

    static func date(fromRawSeconds raw: Double?) -> Date? {
        guard let raw, raw > 0 else { return nil }
        // 有些行会存 0 或极小值表示「从未发生」，这类值转换出来是 2001 年，
        // 当作缺失比显示「2001-01-01」诚实。
        let unix = raw + offset
        guard unix > offset + 86_400 else { return nil }
        return Date(timeIntervalSince1970: unix)
    }
}

enum DateFormat {
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func isoDay(_ date: Date?) -> String? {
        guard let date else { return nil }
        return day.string(from: date)
    }

    static var nowISO8601: String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: Date())
    }
}
