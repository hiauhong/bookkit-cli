import ArgumentParser
import Foundation

/// `--library-dir` 允许覆盖数据目录。
///
/// 存在的理由不只是「灵活」：Apple Books 的库受 TCC 保护，排查问题时
/// 常常需要先把库复制出来再离线分析。没有这个开关就只能干等授权。
struct LibraryOptions: ParsableArguments {
    @Option(
        name: .customLong("library-dir"),
        help: ArgumentHelp(
            "覆盖 Apple Books 文档目录，默认 ~/Library/Containers/com.apple.iBooksX/Data/Documents",
            valueName: "路径"
        )
    )
    var libraryDir: String?

    var documentsDir: URL {
        guard let libraryDir else { return BooksLibrary.defaultDocumentsDir }
        return URL(fileURLWithPath: (libraryDir as NSString).expandingTildeInPath)
    }
}

/// 定位 → WAL 安全复制 → 抽取 → 归类。
///
/// 这里的「归类」只是把 Apple 原始 genre 折成一个领域名（DomainGrouper），
/// 是契约 v1 里 `domains` / `domainId` 的来源；下游可按自定义规则进一步分类。
func loadAppleLibrary(options: LibraryOptions) throws -> Library {
    let located = try BooksLibrary.locate(documentsDir: options.documentsDir)
    let scratch = try BooksLibrary.makeScratch()
    defer { try? FileManager.default.removeItem(at: scratch) }

    let bkCopy = try BooksLibrary.copyForReading(located.bkLibrary, into: scratch)
    // 划线库读不到不该让整条管道失败：划线是增强信息，缺了图谱照样成立。
    let annCopy = try? located.annotations.map {
        try BooksLibrary.copyForReading($0, into: scratch)
    }

    let records = try BooksLibrary.loadBooks(bkLibraryCopy: bkCopy, annotationsCopy: annCopy ?? nil)
    guard !records.isEmpty else {
        throw BooksLibrary.Failure.extractionFailed(
            "书库读到了 0 本书。要么这个库是空的，要么 schema 与预期不符（先跑 bookkit doctor 看看）。"
        )
    }
    return DomainGrouper.assemble(records)
}

/// 数据源。默认 `apple`。要合并两个源，请分别导出再处理。
enum LibrarySource: String, ExpressibleByArgument, CaseIterable {
    case apple
    case weread

    static var helpText: String { "数据源：apple（默认）/ weread。每次导出一个来源" }
}

/// 按数据源装载。
func loadLibrary(options: LibraryOptions, source: LibrarySource = .apple) throws -> Library {
    switch source {
    case .apple:
        return try loadAppleLibrary(options: options)
    case .weread:
        return try WeReadLibrary.load()
    }
}

// MARK: - doctor

struct Doctor: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "诊断 Apple Books 数据访问权限与 schema 兼容性。"
    )

    @OptionGroup var options: LibraryOptions

    @Flag(name: .long, help: "以 JSON 输出，便于脚本或 agent 消费")
    var json = false

    func run() throws {
        let report = diagnose()

        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
        } else {
            printHuman(report)
        }

        if !report.healthy {
            throw ExitCode(1)
        }
    }

    // MARK: 诊断

    struct Report: Codable {
        var healthy: Bool
        var documentsDir: String
        var access: String            // ok | permissionDenied | notFound
        var remedy: String?
        var bkLibrary: DatabaseInfo?
        var annotations: DatabaseInfo?
        var schema: SchemaInfo?
        var bookCount: Int?
    }

    struct DatabaseInfo: Codable {
        var path: String
        var bytes: Int
        var modifiedAt: String?
        var hasWALSidecar: Bool
    }

    struct SchemaInfo: Codable {
        var table: String
        var rowCount: Int?
        var missingKeyColumns: [String]
    }

    /// 我们真正依赖的列。缺哪个会在报告里点名，
    /// 而不是让抽取阶段抛一个用户看不懂的 SQL 错误。
    private static let keyColumns = [
        "ZASSETID", "ZTITLE", "ZAUTHOR", "ZGENRE",
        "ZREADINGPROGRESS", "ZISFINISHED", "ZDATEFINISHED",
        "ZCONTENTTYPE", "ZPAGECOUNT", "ZRATING", "ZLASTENGAGEDDATE",
    ]

    private func diagnose() -> Report {
        let dir = options.documentsDir
        var report = Report(
            healthy: false,
            documentsDir: dir.path,
            access: "ok",
            remedy: nil,
            bkLibrary: nil,
            annotations: nil,
            schema: nil,
            bookCount: nil
        )

        if let failure = BooksLibrary.probeAccess(at: dir) {
            switch failure {
            case .permissionDenied:
                report.access = "permissionDenied"
            default:
                report.access = "notFound"
            }
            report.remedy = String(describing: failure)
            return report
        }

        guard let located = try? BooksLibrary.locate(documentsDir: dir) else {
            report.access = "notFound"
            report.remedy = "目录可读，但里面找不到 BKLibrary 数据库。"
            return report
        }

        report.bkLibrary = describe(located.bkLibrary)
        report.annotations = located.annotations.map { describe($0) }

        // 复制出来再探测 schema——绝不在用户正在用的原库上做任何查询。
        if let scratch = try? BooksLibrary.makeScratch() {
            defer { try? FileManager.default.removeItem(at: scratch) }
            if let copy = try? BooksLibrary.copyForReading(located.bkLibrary, into: scratch),
               let db = try? SQLiteDB(workingCopy: copy.path) {
                let table: String?
                if (try? db.tableExists("ZBKLIBRARYASSET")) == true {
                    table = "ZBKLIBRARYASSET"
                } else if (try? db.tableExists("ZBOOK")) == true {
                    table = "ZBOOK"
                } else {
                    table = nil
                }

                if let table, let cols = try? db.columns(of: table) {
                    let missing = Self.keyColumns.filter { !cols.contains($0) }
                    let rowCount = try? db.scalarInt("SELECT COUNT(*) FROM \(table)")

                    // 这里必须给出「可读图书数」而不是表的原始行数：
                    // doctor 的数字会和 `bookkit dump` 的输出并排被人看到，
                    // 两者差一就会让人怀疑数据管道有问题。
                    // 排除丛书容器行时注意 ZCONTENTTYPE 可为 NULL，
                    // 写成 `<> 5` 会连 NULL 行一起丢掉。
                    let bookCount: Int?
                    if cols.contains("ZCONTENTTYPE") {
                        bookCount = try? db.scalarInt(
                            "SELECT COUNT(*) FROM \(table) WHERE ZCONTENTTYPE IS NULL OR ZCONTENTTYPE <> 5"
                        )
                    } else {
                        bookCount = rowCount
                    }

                    report.schema = SchemaInfo(table: table, rowCount: rowCount, missingKeyColumns: missing)
                    report.bookCount = bookCount
                    report.healthy = true
                } else {
                    report.remedy = "书库存在，但找不到 ZBKLIBRARYASSET / ZBOOK 表。"
                }
            } else {
                report.remedy = "无法读取书库文件，可能需要完全磁盘访问权限。"
            }
        }

        return report
    }

    private func describe(_ url: URL) -> DatabaseInfo {
        let fm = FileManager.default
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let modified = (attrs?[.modificationDate] as? Date).map { DateFormat.isoDay($0) } ?? nil
        return DatabaseInfo(
            path: url.path,
            bytes: (attrs?[.size] as? NSNumber)?.intValue ?? 0,
            modifiedAt: modified,
            hasWALSidecar: fm.fileExists(atPath: url.path + "-wal")
        )
    }

    // MARK: 人读输出

    private func printHuman(_ r: Report) {
        let line = String(repeating: "─", count: 58)
        print("bookkit doctor — Apple Books 数据诊断")
        print(line)
        print("文档目录   \(abbreviate(r.documentsDir))")

        switch r.access {
        case "ok":
            print("访问权限   ✓ 可读")
        case "permissionDenied":
            print("访问权限   ✗ 被 macOS 隐私保护拦截（TCC）")
        default:
            print("访问权限   ✗ 目录不存在")
        }

        if let bk = r.bkLibrary {
            print("书库       \(abbreviate(bk.path))")
            print("           \(humanBytes(bk.bytes))，修改于 \(bk.modifiedAt ?? "未知")")
            if bk.hasWALSidecar {
                print("           ✓ 检测到 WAL 边车文件（含未落盘写入，已一并复制）")
            } else {
                print("           · 无 WAL 边车文件")
            }
        }
        if let ann = r.annotations {
            print("划线库     \(abbreviate(ann.path))")
            print("           \(humanBytes(ann.bytes))")
        } else if r.access == "ok" {
            print("划线库     · 未找到（划线数将全部为 0，不影响图谱）")
        }

        if let s = r.schema {
            print("Schema     \(s.table)，表内 \(s.rowCount ?? 0) 行")
            if s.missingKeyColumns.isEmpty {
                print("           ✓ 关键列齐全")
            } else {
                print("           ! 缺少关键列：\(s.missingKeyColumns.joined(separator: ", "))")
                print("             这些字段会降级为空值，但不影响其余字段。")
            }
        }

        print(line)
        if r.healthy {
            let count = r.bookCount ?? 0
            print("结论       ✓ 就绪，可读图书 \(count) 本。可以运行 bookkit dump 了。")
            if let rows = r.schema?.rowCount, rows != count {
                print("           （表内另有 \(rows - count) 行丛书容器记录，已按规则排除）")
            }
        } else {
            print("结论       ✗ 尚未就绪")
            if let remedy = r.remedy {
                print("")
                print(remedy)
            }
        }
    }

    private func abbreviate(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    private func humanBytes(_ n: Int) -> String {
        let units = ["B", "KB", "MB", "GB"]
        var value = Double(n)
        var unit = 0
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return unit == 0 ? "\(n) B" : String(format: "%.1f %@", value, units[unit])
    }
}

// MARK: - dump

struct Dump: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "导出阅读库为统一的 library.json。"
    )

    @OptionGroup var options: LibraryOptions

    @Option(name: .long, help: ArgumentHelp(LibrarySource.helpText, valueName: "源"))
    var source: LibrarySource = .apple

    @Flag(name: .long, help: "缩进输出，便于人读与 diff")
    var pretty = false

    func run() throws {
        let library = try loadLibrary(options: options, source: source)
        print(try JSONOutput.encode(library, pretty: pretty))
    }
}
