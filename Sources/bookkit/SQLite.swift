import Foundation
import SQLite3

/// 极简 SQLite 只读封装。
///
/// 只做本项目需要的事：打开只读库、查列名、逐行执行查询。
/// 不引入第三方依赖，`import SQLite3` 由 macOS SDK 直接提供。
final class SQLiteDB {
    /// sqlite3 要求传入 SQLITE_TRANSIENT 才会拷贝字符串。
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private var handle: OpaquePointer?
    let path: String

    enum Failure: Error, CustomStringConvertible {
        case open(String, String)
        case prepare(String, String)
        case schema(String)

        var description: String {
            switch self {
            case .open(let p, let m): return "无法打开数据库 \(p): \(m)"
            case .prepare(let s, let m): return "SQL 准备失败: \(m)\n  SQL: \(s)"
            case .schema(let m): return "读取 schema 失败: \(m)"
            }
        }
    }

    /// 打开一个**工作副本**。
    ///
    /// 名称里强调「副本」是有原因的：这里用读写模式打开，调用方必须保证
    /// 传进来的是自己复制出来的文件，绝不能是 Apple Books 正在用的原库。
    ///
    /// 为什么不用纯只读模式打开：WAL 模式的库在缺少 `-shm` 文件时，
    /// **只读连接根本建立不起来**，会直接报 `unable to open database file`。
    /// 而 Apple Books 的库恒定是 WAL 模式，只要它被正常关闭过
    /// （边车文件已被 checkpoint 删除），只读打开就必然失败——
    /// 也就是说纯只读实现会让这个工具在真实环境里完全不可用。
    /// 我们操作的永远是副本，所以读写打开 + `query_only` 保护，
    /// 语义上依然是只读，但不会再撞上这个坑。
    init(workingCopy path: String) throws {
        self.path = path
        var h: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(path, &h, flags, nil) == SQLITE_OK, let opened = h else {
            let msg = h.map { String(cString: sqlite3_errmsg($0)) } ?? "未知错误"
            if let h { sqlite3_close(h) }
            throw Failure.open(path, msg)
        }
        self.handle = opened

        // 双保险：即使连接是可写的，也禁止任何语句修改数据。
        // 副本被写坏不影响用户数据，但静默改写副本会让调试结果不可信。
        sqlite3_exec(opened, "PRAGMA query_only = ON", nil, nil, nil)
    }

    deinit {
        if let handle { sqlite3_close(handle) }
    }

    /// 列出某张表真实存在的列。
    ///
    /// 这个项目**必须**这么做：Apple Books 的 Core Data schema 在不同 macOS 版本上
    /// 会增删列，硬编码列名会在某个系统版本上直接查询失败。先探测再查询，
    /// 缺列就降级，而不是整个命令崩掉。
    func columns(of table: String) throws -> Set<String> {
        let sql = "PRAGMA table_info(\(table))"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Failure.prepare(sql, lastError)
        }
        defer { sqlite3_finalize(stmt) }

        var names = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 1) {
                names.insert(String(cString: c))
            }
        }
        return names
    }

    func tableExists(_ table: String) throws -> Bool {
        let sql = "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Failure.prepare(sql, lastError)
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, table, -1, Self.transient)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// 执行查询，把每行交给 `row`。
    ///
    /// `row` 收到的是 `Row`，取值方法全部对 NULL 安全——Apple Books 的布尔列
    /// 是 `1` 或 `NULL`（不是 0），整数列也大量为 NULL，所以取值为空必须是
    /// 一等公民而不是异常路径。
    func query(_ sql: String, _ row: (Row) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw Failure.prepare(sql, lastError)
        }
        defer { sqlite3_finalize(stmt) }

        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            if rc != SQLITE_ROW { throw Failure.prepare(sql, lastError) }
            row(Row(stmt: stmt!))
        }
    }

    /// 单值查询便捷方法（取第一行第一列）。
    func scalarInt(_ sql: String) throws -> Int? {
        var result: Int?
        try query(sql) { r in
            if result == nil, !r.isNull(0) { result = r.int(0) }
        }
        return result
    }

    private var lastError: String {
        guard let handle else { return "连接已关闭" }
        return String(cString: sqlite3_errmsg(handle))
    }
}

/// 一行结果。所有取值方法都对 NULL 安全。
struct Row {
    private let stmt: OpaquePointer

    init(stmt: OpaquePointer) {
        self.stmt = stmt
    }

    func isNull(_ i: Int32) -> Bool {
        sqlite3_column_type(stmt, i) == SQLITE_NULL
    }

    func int(_ i: Int32) -> Int? {
        guard !isNull(i) else { return nil }
        return Int(sqlite3_column_int64(stmt, i))
    }

    func double(_ i: Int32) -> Double? {
        guard !isNull(i) else { return nil }
        return sqlite3_column_double(stmt, i)
    }

    func string(_ i: Int32) -> String? {
        guard !isNull(i), let c = sqlite3_column_text(stmt, i) else { return nil }
        let s = String(cString: c).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    /// Apple Books 的布尔列是 `1` 或 `NULL`；某些列偶尔出现 0。
    func bool(_ i: Int32) -> Bool {
        guard let v = int(i) else { return false }
        return v != 0
    }
}
