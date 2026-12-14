import Foundation

/// 定位并安全读取 Apple Books 的 SQLite 数据库。
///
/// 这个文件里的三条纪律来自实测，改动前请先读 `docs/apple-books-schema.md`：
///
/// 1. **必须复制后再读。** Books 以 WAL 模式持有这些库，直接打开原库会读到
///    未 checkpoint 的旧数据，甚至撞上锁冲突。`.sqlite` / `-wal` / `-shm`
///    三个文件必须一起复制。
/// 2. **表名和列名都要探测。** Core Data 的 schema 随 macOS 版本变化，
///    硬编码列名早晚会在某个系统版本上炸掉。
/// 3. **访问受 TCC 保护。** 读不到就是缺「完全磁盘访问」权限，不是文件不存在，
///    两者必须给出完全不同的提示。
enum BooksLibrary {
    /// 默认的 Books 文档目录（受 TCC 保护）。
    static var defaultDocumentsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Containers/com.apple.iBooksX/Data/Documents")
    }

    /// 当前运行的可执行文件路径。
    ///
    /// 授权指引里必须给出**具体是哪个文件**：TCC 要求用户把某个二进制加进
    /// 「完全磁盘访问权限」列表，说「给 bookkit 授权」而不给路径，
    /// 用户只能靠猜（`which bookkit` 在他们 PATH 里未必存在）。
    static var executablePath: String {
        Bundle.main.executablePath ?? CommandLine.arguments.first ?? "bookkit"
    }

    struct Located {
        var bkLibrary: URL
        var annotations: URL?
    }

    enum Failure: Error, CustomStringConvertible {
        case notFound(String)
        case permissionDenied(String)
        case extractionFailed(String)

        var description: String {
            switch self {
            case .notFound(let p):
                return "找不到 Apple Books 数据库。\n  查找位置: \(p)\n  确认这台机器上用过「图书」App。"
            case .permissionDenied(let p):
                return """
                没有权限读取 Apple Books 数据（macOS 隐私保护拦截）。
                  数据路径: \(p)
                  当前程序: \(executablePath)

                  需要授予「完全磁盘访问权限」
                  （系统设置 → 隐私与安全性 → 完全磁盘访问权限）。

                  该把哪个程序加进列表，取决于**谁启动了 bookkit**：
                    · 在终端里手动敲命令 → TCC 把权限记在**终端 App** 上
                      （Terminal / Warp / iTerm），要把终端 App 加进去。
                      给 bookkit 二进制单独授权在这个场景下可能不生效。
                    · 由 launchd、后台服务或某个 .app 拉起 → 负责进程就是
                      bookkit 自身，把上面那个「当前程序」路径加进去即可。

                  开关打开后重新运行本命令。TCC 会缓存旧判断，
                  必要时退出终端重开再试。
                """
            case .extractionFailed(let m):
                return "读取书籍数据失败: \(m)"
            }
        }
    }

    /// 判断某个路径的读取失败到底是「权限」还是「不存在」。
    ///
    /// 这个区分至关重要：`Operation not permitted` 需要用户去授权，
    /// `No such file` 只需要换个路径，混为一谈会把用户引向错误的自救方向。
    static func classify(_ error: Error, path: String) -> Failure {
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain, ns.code == Int(EPERM) || ns.code == Int(EACCES) {
            return .permissionDenied(path)
        }
        if ns.domain == NSCocoaErrorDomain,
           ns.code == NSFileReadNoPermissionError || ns.code == NSFileReadNoSuchFileError {
            return ns.code == NSFileReadNoPermissionError ? .permissionDenied(path) : .notFound(path)
        }
        return .notFound(path)
    }

    /// 探测容器是否可读。返回 `nil` 表示可读，否则返回失败原因。
    static func probeAccess(at documentsDir: URL) -> Failure? {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: documentsDir.path, isDirectory: &isDir) else {
            return .notFound(documentsDir.path)
        }
        do {
            _ = try fm.contentsOfDirectory(atPath: documentsDir.path)
            return nil
        } catch {
            return classify(error, path: documentsDir.path)
        }
    }

    /// 在给定目录下按前缀匹配数据库文件。
    ///
    /// 文件名里的数字后缀跨安装不固定（`BKLibrary-1-091020131601.sqlite`），
    /// 所以只匹配前缀，绝不硬编码完整文件名。
    private static func findDatabase(in dir: URL, prefix: String) -> URL? {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return nil }

        let candidates = entries
            .filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "sqlite" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }

        // 同前缀多份时取修改时间最新的那份。
        return candidates.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
    }

    /// 定位数据库。`documentsDir` 可被 `--library-dir` 覆盖（测试与排查用）。
    static func locate(documentsDir: URL) throws -> Located {
        if let failure = probeAccess(at: documentsDir) {
            throw failure
        }

        let bkDir = documentsDir.appendingPathComponent("BKLibrary")
        guard let bk = findDatabase(in: bkDir, prefix: "BKLibrary-1-")
                ?? findDatabase(in: bkDir, prefix: "BKLibrary-") else {
            throw Failure.notFound(bkDir.path)
        }

        let annDir = documentsDir.appendingPathComponent("AEAnnotation")
        let ann = findDatabase(in: annDir, prefix: "AEAnnotation")

        return Located(bkLibrary: bk, annotations: ann)
    }

    /// 把数据库和它的 WAL 边车文件一起复制到临时目录，返回副本路径。
    ///
    /// 只复制主库会丢掉最近未 checkpoint 的写入（用户刚读完一本书的进度
    /// 很可能就丢在这里），所以 `-wal` / `-shm` 必须同行。
    static func copyForReading(_ source: URL, into scratch: URL) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: scratch, withIntermediateDirectories: true)

        let dest = scratch.appendingPathComponent(source.lastPathComponent)
        try? fm.removeItem(at: dest)
        do {
            try fm.copyItem(at: source, to: dest)
        } catch {
            throw classify(error, path: source.path)
        }

        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(fileURLWithPath: source.path + suffix)
            guard fm.fileExists(atPath: sidecar.path) else { continue }
            let destSidecar = URL(fileURLWithPath: dest.path + suffix)
            try? fm.removeItem(at: destSidecar)
            try? fm.copyItem(at: sidecar, to: destSidecar)
        }
        return dest
    }

    /// 建立新的临时工作目录。
    static func makeScratch() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bookkit-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 读取书库主表。
    ///
    /// 表名优先 `ZBKLIBRARYASSET`（当前 macOS），回退 `ZBOOK`（旧版本）。
    static func loadBooks(bkLibraryCopy: URL, annotationsCopy: URL?) throws -> [BookRecord] {
        let db = try SQLiteDB(workingCopy: bkLibraryCopy.path)

        let table: String
        if try db.tableExists("ZBKLIBRARYASSET") {
            table = "ZBKLIBRARYASSET"
        } else if try db.tableExists("ZBOOK") {
            table = "ZBOOK"
        } else {
            throw Failure.extractionFailed(
                "书库库里既没有 ZBKLIBRARYASSET 也没有 ZBOOK 表，schema 可能又变了。"
            )
        }

        let cols = try db.columns(of: table)
        guard !cols.isEmpty else {
            throw Failure.extractionFailed("表 \(table) 读不到任何列。")
        }

        let highlightCounts = annotationsCopy.map { loadHighlightCounts($0) } ?? [:]

        // 缺列一律以 NULL 占位，让下游拿到 nil 而不是崩溃。
        //
        // 注意这里生成的是 COALESCE 而不是「取第一个存在的列」：
        // 回退要发生在**值的层面**，不是列的层面。ZTITLE 存在但某一行为
        // NULL 是常态（Apple 有时只填 ZSORTTITLE），只判断列存在性会把这
        // 些书整本丢掉。NULLIF(TRIM(...), '') 让空白标题也能正确回退。
        func pick(_ names: [String]) -> String {
            let present = names.filter { cols.contains($0) }
            switch present.count {
            case 0:
                return "NULL"
            case 1:
                return "NULLIF(TRIM(\(present[0])), '')"
            default:
                let terms = present.map { "NULLIF(TRIM(\($0)), '')" }
                return "COALESCE(" + terms.joined(separator: ", ") + ")"
            }
        }

        // 投影写成表，SQL 的列顺序和行取值的索引都由它派生。
        // 这样「SQL 里第几列」和「r.int(第几个)」不可能再对不上——
        // 手写两遍顺序一定会错位，而且错位后读到的还是合法值，静默出错数据。
        let projection: [(alias: String, columns: [String])] = [
            ("assetId", ["ZASSETID"]),
            ("title", ["ZTITLE", "ZSORTTITLE"]),
            ("author", ["ZAUTHOR", "ZSORTAUTHOR"]),
            ("genre", ["ZGENRE"]),
            ("language", ["ZLANGUAGE"]),
            ("pageCount", ["ZPAGECOUNT"]),
            ("progress", ["ZREADINGPROGRESS"]),
            ("isFinished", ["ZISFINISHED"]),
            ("dateFinished", ["ZDATEFINISHED"]),
            ("lastEngaged", ["ZLASTENGAGEDDATE", "ZLASTOPENDATE"]),
            ("rating", ["ZRATING"]),
            ("contentType", ["ZCONTENTTYPE"]),
        ]

        var index: [String: Int32] = [:]
        for (i, field) in projection.enumerated() { index[field.alias] = Int32(i) }

        let selectList = projection
            .map { "\(pick($0.columns)) AS \($0.alias)" }
            .joined(separator: ",\n       ")
        let sql = "SELECT \(selectList)\nFROM \(table)"

        var books: [BookRecord] = []
        try db.query(sql) { r in
            guard let assetId = r.string(index["assetId"]!) else { return }
            guard let title = r.string(index["title"]!) else { return }

            let contentType = r.int(index["contentType"]!)
            // ZCONTENTTYPE = 5 是「丛书容器行」，不是一本可读的书。
            // 不排除掉，每套丛书都会在统计里多算一本。
            if contentType == 5 { return }

            let progress = r.double(index["progress"]!).map { min(max($0, 0), 1) }

            books.append(BookRecord(
                assetId: assetId,
                title: title,
                author: r.string(index["author"]!),
                genre: r.string(index["genre"]!),
                language: r.string(index["language"]!),
                pageCount: r.int(index["pageCount"]!),
                readingProgress: progress,
                isFinished: r.bool(index["isFinished"]!),
                dateFinished: CoreDataEpoch.date(fromRawSeconds: r.double(index["dateFinished"]!)),
                lastEngagedAt: CoreDataEpoch.date(fromRawSeconds: r.double(index["lastEngaged"]!)),
                rating: r.int(index["rating"]!) ?? 0,
                highlightCount: highlightCounts[assetId] ?? 0,
                contentType: contentType,
                source: "apple",
                path: nil
            ))
        }
        return books
    }

    /// 统计每本书的划线数（跨库，靠 assetId 关联）。
    ///
    /// 库里读不到就静默返回空表：划线是增强信息，不该让整个命令失败。
    private static func loadHighlightCounts(_ copy: URL) -> [String: Int] {
        guard let db = try? SQLiteDB(workingCopy: copy.path) else { return [:] }
        guard (try? db.tableExists("ZAEANNOTATION")) == true else { return [:] }
        guard let cols = try? db.columns(of: "ZAEANNOTATION"),
              cols.contains("ZANNOTATIONASSETID") else { return [:] }

        // 软删除列若存在则排除已删项；用 IS NULL OR = 0 是因为
        // Core Data 的布尔列是 1/NULL 而不是 1/0。
        let notDeleted = cols.contains("ZANNOTATIONDELETED")
            ? "AND (ZANNOTATIONDELETED IS NULL OR ZANNOTATIONDELETED = 0)"
            : ""
        let hasText = cols.contains("ZANNOTATIONSELECTEDTEXT")
            ? "AND ZANNOTATIONSELECTEDTEXT IS NOT NULL"
            : ""

        let sql = """
        SELECT ZANNOTATIONASSETID, COUNT(*)
        FROM ZAEANNOTATION
        WHERE ZANNOTATIONASSETID IS NOT NULL \(notDeleted) \(hasText)
        GROUP BY ZANNOTATIONASSETID
        """

        var counts: [String: Int] = [:]
        try? db.query(sql) { r in
            if let id = r.string(0), let n = r.int(1) { counts[id] = n }
        }
        return counts
    }
}
