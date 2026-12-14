import Foundation

/// 把 Apple 的原始 genre 字符串归类成图谱的一级「领域」节点。
///
/// 策略（已与用户确认）：**ZGENRE 直取打底**，这里只做确定性的规范化与同义合并；
/// genre 为空的书落到「未分类」。用 LLM 补全空值 / 进一步细分是后续增量，
/// 不放在这条确定性路径上——图谱每次生成的结果必须可复现。
enum DomainGrouper {
    /// 未归类书籍的兜底领域名。
    static let uncategorized = "未分类"

    /// Apple Books 的 genre 来自 BISAC 类目，粒度偏西文出版业。
    /// 这里映射成更适合个人知识图谱的中文领域名；同一领域的多个原始类目
    /// 通过映射到同一个值来合并（例如 Computers 与 Technology & Engineering
    /// 都归入「技术与工程」）。
    ///
    /// 表中没有的 genre 原样保留——宁可显示一个陌生的英文类目，
    /// 也不要擅自把它塞进错误的领域。
    private static let catalog: [String: String] = [
        // 技术与工程
        "computers": "技术与工程",
        "technology & engineering": "技术与工程",
        "technology and engineering": "技术与工程",
        "computers & technology": "技术与工程",
        "engineering": "技术与工程",
        "design": "设计与创意",
        "design & graphics": "设计与创意",
        "art": "艺术",
        "graphic design": "设计与创意",
        "architecture": "建筑",
        "photography": "摄影",
        "music": "音乐",
        "performing arts": "表演艺术",

        // 商业与社会
        "business & economics": "商业与经济",
        "business": "商业与经济",
        "economics": "商业与经济",
        "finance": "商业与经济",
        "self-help": "自我提升",
        "self help": "自我提升",
        "personal development": "自我提升",
        "psychology": "心理学",
        "social science": "社会科学",
        "sociology": "社会科学",
        "political science": "政治与社会科学",
        "law": "法律",
        "education": "教育",
        "language arts & disciplines": "语言与传播",
        "language arts and disciplines": "语言与传播",
        "communication": "语言与传播",
        "literary criticism": "文学批评",

        // 自然科学
        "science": "自然科学",
        "mathematics": "数学",
        "nature": "自然科学",
        "medical": "医学",
        "health & fitness": "健康",
        "health and fitness": "健康",

        // 人文
        "history": "历史",
        "philosophy": "哲学",
        "religion": "宗教",
        "biography & autobiography": "传记",
        "biography and autobiography": "传记",
        "true crime": "纪实",

        // 文学
        "fiction": "文学小说",
        "literary fiction": "文学小说",
        "literature": "文学小说",
        "poetry": "诗歌",
        "drama": "戏剧",
        "comics & graphic novels": "漫画",
        "comics and graphic novels": "漫画",
        "humor": "幽默",

        // 生活
        "cooking": "饮食",
        "cookbooks": "饮食",
        "travel": "旅行",
        "sports & recreation": "运动与休闲",
        "sports and recreation": "运动与休闲",
        "crafts & hobbies": "手工艺",
        "crafts and hobbies": "手工艺",
        "house & home": "家居",
        "house and home": "家居",
        "gardening": "园艺",
        "family & relationships": "家庭与关系",
        "family and relationships": "家庭与关系",
        "pets": "宠物",
        "reference": "参考工具",
        "study aids": "学习辅助",
        "transportation": "交通",
    ]

    /// 归类单个 genre。
    ///
    /// `title` 用来识别「genre 其实就是书名」——侧载 epub 的 `dc:subject`
    /// 经常被塞进书名本身或整段版权信息，那是**值**层面的脏，必须在归类前拦掉。
    static func canonicalName(genre: String?, title: String? = nil, source: String? = nil) -> String {
        guard let genre else { return uncategorized }
        var trimmed = genre.trimmingCharacters(in: .whitespacesAndNewlines)
        // 微信读书的分类是两级（`经济理财-商业`），领域用**一级**。
        // 只对微读侧切：Apple 的 BISAC 里有 `Self-Help`、`Language Arts & Disciplines`
        // 这种自带连字符的合法类目，盲切会得到「Self」这种不存在的领域。
        if source == "weread", let cut = trimmed.firstIndex(where: { $0 == "-" || $0 == "－" }) {
            let head = String(trimmed[trimmed.startIndex..<cut]).trimmingCharacters(in: .whitespaces)
            if !head.isEmpty { trimmed = head }
        }
        let key = trimmed.lowercased()
        guard !key.isEmpty else { return uncategorized }
        // 占位串要当「没有分类」处理。
        // Apple 对元数据缺失的书可能填 "Unknown" 之类的占位值；如果照原样
        // 透传，图谱里就会凭空长出一个叫「Unknown」的领域节点——
        // 那是假领域，会把真正没分类的书拆成两块。
        if placeholders.contains(key) { return uncategorized }
        // 白名单优先：catalog 里是**已确认的真分类**，哪怕名字很长
        // （`Technology & Engineering` 24 字符、`Language Arts & Disciplines` 27 字符）。
        // 启发式只作用于白名单之外的值——那里才是脏值的老家。
        // 顺序反了会误杀真分类，这条被冒烟里的「工程学导论 / Technology & Engineering」
        // 当场抓到过（技术领域从 3 本掉到 2 本）。
        if let mapped = catalog[key] { return mapped }
        // genre 存在、但本身不是分类（是描述 / 版权页引用 / 书名 / 账号）。
        if looksLikeNonCategory(trimmed, title: title) { return uncategorized }
        return trimmed
    }

    /// 过长的字段通常包含整段内容介绍或版权信息。
    static let maxCategoryLength = 20

    /// 版权页特征。命中任何一个就说明这个值是从版权页抄下来的一整行。
    private static let citationMarkers = ["著", "出版社", "出版发行", "出版公司", "ISBN", "印刷", "版次", "印次"]

    /// genre 的原始值**本身不是分类**时返回 true。
    ///
    /// 判据刻意保守：**只杀明显不是分类的**。本项目的既定原则是「宁可显示一个
    /// 陌生的英文类目，也不要擅自把它塞进错误的领域」，所以这里一条都不涉及
    /// 「这个分类好不好」——只判断「它是不是一个分类」。
    /// `Common Lisp` / `Meta-learning` / `公司研究` 这类单本书的冷门学科照留。
    static func looksLikeNonCategory(_ raw: String, title: String?) -> Bool {
        // 1. 太长：分类名不会有二十多个字
        if raw.count > maxCategoryLength { return true }
        // 2. 版权页引用：例如「甲著.星湖.云舟出版社,2010.07.」
        if citationMarkers.contains(where: raw.contains) { return true }
        if raw.range(of: #"\d{4}\s*[.\-/]\s*\d{1,2}"#, options: .regularExpression) != nil { return true }
        // 3. 账号 / 联系方式：例如「微信example_user」
        if raw.range(of: #"(?i)(微信|weixin|vx|qq)\s*[a-z0-9_]{3,}"#, options: .regularExpression) != nil {
            return true
        }
        // 4. 就是书名本身，或者把书名整段包在里面（版权页那行就是这种）。
        //    方向很重要：只判「genre 包含书名」，**不判**「书名包含 genre」——
        //    后者会误杀《经济学原理》的 genre「经济学」。
        if let title {
            let g = normalizedForCompare(raw), t = normalizedForCompare(title)
            if t.count >= 4 && (g == t || g.contains(t)) { return true }
        }
        return false
    }

    /// 只留字母数字与汉字，用于「genre 是不是书名」的比较。
    private static func normalizedForCompare(_ s: String) -> String {
        String(s.lowercased().unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0.value > 0x2E80
        }.map(Character.init))
    }

    /// 表示「没有分类」而非「某个分类」的值。
    private static let placeholders: Set<String> = [
        "unknown", "uncategorized", "unclassified", "none", "null", "n/a", "na",
        "not applicable", "no genre", "general", "-", "—",
        // 无信息量的容器类标签：它们不描述学科，只描述「这是个电子文件」
        "e-book", "ebook", "e书", "电子书", "图书", "book", "books",
        "未知", "未分类", "未归类", "暂无分类", "无分类", "其他",
    ]

    /// 领域节点的稳定 id。
    ///
    /// 用规范化后的名称本身作 id：它天然稳定（同样的库每次生成结果一致），
    /// 也让生成的 HTML 在 diff 时可读。名称经映射后已天然唯一，不需要哈希。
    static func domainId(for name: String) -> String {
        "d:" + name
    }

    /// 把书籍列表按领域分组，并算出每个领域的聚合统计。
    ///
    /// 领域按书籍数降序排列——图谱里越大的领域越靠前，
    /// 布局和力导向的初始位置会因此更稳定。
    static func group(_ records: [BookRecord]) -> (domains: [Library.Domain], books: [Library.Book]) {
        var booksByDomain: [String: [BookRecord]] = [:]

        for record in records {
            let name = canonicalName(genre: record.genre, title: record.title, source: record.source)
            booksByDomain[name, default: []].append(record)
        }

        var domains: [Library.Domain] = []
        var books: [Library.Book] = []

        // 排序：先按书量降序，同量再按名称，保证输出确定（可 diff、可测试）。
        let ordered = booksByDomain.sorted { a, b in
            if a.value.count != b.value.count { return a.value.count > b.value.count }
            return a.key < b.key
        }

        for (name, group) in ordered {
            let id = domainId(for: name)
            let finished = group.filter(\.isFinished).count
            // 「在读」的定义：有进度但没读完。进度为 nil 且未读完 = 未读，
            // 不能算在读——那只是「加进库里但还没打开」。
            let reading = group.filter { !$0.isFinished && ($0.readingProgress ?? 0) > 0 }.count
            let highlights = group.reduce(0) { $0 + $1.highlightCount }

            domains.append(Library.Domain(
                id: id,
                name: name,
                bookCount: group.count,
                finishedCount: finished,
                readingCount: reading,
                highlights: highlights
            ))

            for record in group.sorted(by: { $0.title < $1.title }) {
                books.append(Library.Book(
                    assetId: record.assetId,
                    title: record.title,
                    author: record.author,
                    domainId: id,
                    progress: record.readingProgress,
                    isFinished: record.isFinished,
                    finishedAt: DateFormat.isoDay(record.dateFinished),
                    lastEngagedAt: DateFormat.isoDay(record.lastEngagedAt),
                    pageCount: record.pageCount,
                    rating: record.rating,
                    highlightCount: record.highlightCount,
                    language: record.language,
                    source: record.source,
                    path: record.path,
                    genre: record.genre,
                    contentType: record.contentType
                ))
            }
        }

        return (domains, books)
    }

    /// 组装完整的 `library.json`。
    static func assemble(_ records: [BookRecord]) -> Library {
        let (domains, books) = group(records)

        // 已读完的书即使进度字段是 0 也算读完——Apple 有时只翻 ZISFINISHED
        // 而不更新 ZREADINGPROGRESS。
        let finished = books.filter(\.isFinished).count
        let reading = books.filter { !$0.isFinished && ($0.progress ?? 0) > 0 }.count
        let unread = books.count - finished - reading

        return Library(
            generatedAt: DateFormat.nowISO8601,
            stats: Library.Stats(
                total: books.count,
                finished: finished,
                reading: reading,
                unread: unread,
                highlights: books.reduce(0) { $0 + $1.highlightCount }
            ),
            domains: domains,
            books: books
        )
    }
}
