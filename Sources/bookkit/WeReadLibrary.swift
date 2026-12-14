import Foundation

/// 微信读书抽取层 —— 官方 Agent Gateway（`POST i.weread.qq.com/api/agent/gateway`）。
///
/// 为什么不是官方 skill / 第三方插件：官方 skill 只是一份 md 文档，插件是给
/// 「对话里查书架」用的编排层。bookkit 的产物是**单个自包含二进制**，所以这里
/// 直接说 HTTP，零新依赖（只用 Foundation）。
///
/// 抽取结果喂给同一个 `BookRecord → DomainGrouper → Library` 管道：微读的
/// 一级分类（`经济理财-商业` 切成 `经济理财`）当 genre 传进去，未知 genre
/// 原样保留的既有规则正好产出一级分类那一层领域，不需要给 DomainGrouper
/// 加微读特例，数据契约也不必动。
enum WeReadLibrary {
    static let gateway = URL(string: "https://i.weread.qq.com/api/agent/gateway")!
    /// 官方 skill 包版本。每次请求必须带；服务端用回包里的 `upgrade_info` 通知升级。
    static let skillVersion = "1.0.4"
    static let keychainService = "bookkit-weread"

    enum Failure: Error, CustomStringConvertible {
        case missingKey
        case http(Int, String)
        case badPayload(String)
        case noBooks

        var description: String {
            switch self {
            case .missingKey:
                return """
                找不到微信读书 API Key。二选一：
                  · 钥匙串（推荐）：security add-generic-password -a "$USER" -s \(keychainService) -w
                  · 环境变量（临时）：export WEREAD_API_KEY=wrk-xxxx
                Key 在 https://weread.qq.com/r/weread-skills 扫码领取。
                """
            case .http(let code, let detail):
                // 鉴权失败要把「怎么办」说清楚，但**绝不能把 key 回显出来**。
                if code == 401 || code == 403 || detail.contains("-2013") {
                    return """
                    网关拒绝鉴权（HTTP \(code)，errcode -2013）：Key 无效或已被重置。
                      去 https://weread.qq.com/r/weread-skills 重新领取，再覆盖钥匙串里的旧值。
                    """
                }
                return "网关 HTTP \(code)：\(detail)"
            case .badPayload(let m):
                return "网关回包无法解析：\(m)"
            case .noBooks:
                return "微信读书书架是空的（或回包结构变了）。"
            }
        }
    }

    /// 限流。实测：约 145 次 / 54 秒后被掐，`HTTP 499 + errcode -2014`。
    struct RateLimited: Error {}

    // MARK: - key

    static func apiKey() throws -> String {
        if let k = ProcessInfo.processInfo.environment["WEREAD_API_KEY"],
           !k.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return k.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let k = keychainKey() { return k }
        throw Failure.missingKey
    }

    /// 钥匙串读取。用 `/usr/bin/security` 而不是 Security.framework：
    /// 少一个链接依赖，而且命令行工具在非 GUI 上下文里没有授权弹窗可点，
    /// `security` 配合 `-A` 存的条目能直接读到（存法见上面报错里的命令）。
    private static func keychainKey() -> String? {
        func read(account: Bool) -> String? {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            var args = ["find-generic-password"]
            if account { args += ["-a", NSUserName()] }
            args += ["-s", keychainService, "-w"]
            proc.arguments = args
            let out = Pipe()
            proc.standardOutput = out
            proc.standardError = Pipe()
            do { try proc.run() } catch { return nil }
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return (text?.isEmpty ?? true) ? nil : text
        }
        return read(account: true) ?? read(account: false)
    }

    // MARK: - transport

    /// 网关调用可以注入，这样冒烟测试能离线跑整条管道（见 `FixtureTransport`）。
    protocol Transport {
        func call(_ api: String, params: [String: Any]) throws -> [String: Any]
    }

    static func transport() throws -> Transport {
        if let path = ProcessInfo.processInfo.environment["BOOKKIT_WEREAD_FIXTURE"], !path.isEmpty {
            return try FixtureTransport(path: path)
        }
        return LiveTransport(key: try apiKey())
    }

    struct LiveTransport: Transport {
        let key: String

        private final class Box: @unchecked Sendable {
            var result: Result<[String: Any], Error>?
        }

        func call(_ api: String, params: [String: Any]) throws -> [String: Any] {
            var body = params
            body["api_name"] = api
            body["skill_version"] = skillVersion

            var req = URLRequest(url: gateway)
            req.httpMethod = "POST"
            req.timeoutInterval = 30
            req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)

            let box = Box()
            let sem = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: req) { data, response, error in
                defer { sem.signal() }
                if let error { box.result = .failure(error); return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if status == 499 || text.contains("-2014") { box.result = .failure(RateLimited()); return }
                guard (200..<300).contains(status) else {
                    box.result = .failure(Failure.http(status, String(text.prefix(200)))); return
                }
                do {
                    let obj = try JSONSerialization.jsonObject(with: data ?? Data())
                    guard let dict = obj as? [String: Any] else {
                        box.result = .failure(Failure.badPayload("顶层不是对象")); return
                    }
                    box.result = .success(dict)
                } catch {
                    box.result = .failure(Failure.badPayload(error.localizedDescription))
                }
            }.resume()
            sem.wait()

            guard let result = box.result else { throw Failure.badPayload("请求没有回包") }
            let payload = try result.get()

            // 官方要求：出现 upgrade_info 必须停下来先升级，不能忽略。
            if let upgrade = payload["upgrade_info"] {
                FileHandle.standardError.write(Data("⚠ 微信读书要求升级 skill 版本：\(upgrade)\n".utf8))
            }
            if let code = payload["errcode"] as? Int, code != 0 {
                throw Failure.http(200, "errcode=\(code) \(payload["errmsg"] ?? "")")
            }
            return payload
        }
    }

    /// 离线回放：读一个 JSON，按 api_name 分发。`/user/notebooks` 是多页数组，
    /// 每次调用给下一页——分页逻辑本身也要被测到，否则「只拉第一页」这种 bug
    /// 在真机上才暴露。
    final class FixtureTransport: Transport {
        private let responses: [String: Any]
        private var notebookPage = 0

        init(path: String) throws {
            let data = try Data(contentsOf: URL(fileURLWithPath: (path as NSString).expandingTildeInPath))
            let obj = try JSONSerialization.jsonObject(with: data)
            guard let dict = obj as? [String: Any], let responses = dict["responses"] as? [String: Any] else {
                throw Failure.badPayload("fixture 里没有 responses 对象")
            }
            self.responses = responses
        }

        func call(_ api: String, params: [String: Any]) throws -> [String: Any] {
            guard let entry = responses[api] else {
                throw Failure.badPayload("fixture 里没有 \(api) 的回包")
            }
            if let pages = entry as? [[String: Any]] {
                let page = pages.indices.contains(notebookPage) ? pages[notebookPage] : [:]
                notebookPage += 1
                return page
            }
            if api == "/book/getprogress",
               let byId = entry as? [String: Any],
               let bookId = params["bookId"] as? String,
               let one = byId[bookId] as? [String: Any] {
                return one
            }
            guard let dict = entry as? [String: Any] else {
                throw Failure.badPayload("\(api) 的回包不是对象")
            }
            return dict
        }
    }

    // MARK: - 抽取

    /// 进度缓存。逐本 `/book/getprogress` 是这个网关唯一「贵」的地方
    /// 每本书需一次请求，因此缓存进度以支持断点续传。
    private static var cacheURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("bookkit/weread-progress.json")
    }

    private static func loadCache() -> [String: [String: Any]] {
        guard let data = try? Data(contentsOf: cacheURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let books = obj["books"] as? [String: [String: Any]] else { return [:] }
        return books
    }

    private static func saveCache(_ books: [String: [String: Any]]) {
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        let payload: [String: Any] = ["books": books, "savedAt": DateFormat.nowISO8601]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: cacheURL)
        }
    }

    static func load(progress: ((Int, Int) -> Void)? = nil) throws -> Library {
        let transport = try transport()
        // fixture 模式下**必须绕过缓存**：缓存按 readUpdateTime 命中，改了 fixture
        // 却读到上一轮的缓存，测试就不再是幂等的了。
        let useCache = ProcessInfo.processInfo.environment["BOOKKIT_WEREAD_FIXTURE"] == nil

        let shelf = try transport.call("/shelf/sync", params: [:])
        guard let rawBooks = shelf["books"] as? [[String: Any]], !rawBooks.isEmpty else {
            throw Failure.noBooks
        }

        // 划线数：/shelf/sync 不返回任何笔记字段，必须走笔记本概览（分页）。
        var noteCount: [String: Int] = [:]
        var lastSort: Int?
        for _ in 0..<40 {
            var params: [String: Any] = ["count": 100]
            if let lastSort { params["lastSort"] = lastSort }
            let page = try transport.call("/user/notebooks", params: params)
            let items = page["books"] as? [[String: Any]] ?? []
            for item in items {
                if let id = item["bookId"] as? String {
                    noteCount[id] = (item["noteCount"] as? Int) ?? 0
                }
            }
            if (page["hasMore"] as? Int) != 1 || items.isEmpty { break }
            lastSort = items.last?["sort"] as? Int
        }

        var cache = useCache ? loadCache() : [:]
        var records: [BookRecord] = []
        var done = 0
        // 稳态间隔。第一版没有这个：一路猛打 → 撞限流 → 等 20s → 再猛打，
        // 频繁重试会增加等待时间。首次限流后把间隔
        // 固定到 0.6s（≈100 次/分，低于实测 ≈160 次/分 的被掐线）。
        var steadyDelay: TimeInterval = 0

        for raw in rawBooks {
            guard let bookId = raw["bookId"] as? String else { continue }
            let readUpdateTime = raw["readUpdateTime"] as? Int

            // 断点续传：readUpdateTime 没变就不重拉
            var rec = cache[bookId]
            if rec == nil || (rec?["readUpdateTime"] as? Int) != readUpdateTime {
                var attempt = 0
                while true {
                    do {
                        let payload = try transport.call("/book/getprogress", params: ["bookId": bookId])
                        let book = payload["book"] as? [String: Any] ?? [:]
                        rec = [
                            "progress": book["progress"] as? Int ?? NSNull(),
                            "finishTime": book["finishTime"] as? Int ?? NSNull(),
                            "recordReadingTime": book["recordReadingTime"] as? Int ?? NSNull(),
                            "readUpdateTime": readUpdateTime ?? NSNull(),
                        ]
                        cache[bookId] = rec
                        if steadyDelay > 0 { Thread.sleep(forTimeInterval: steadyDelay) }
                        break
                    } catch is RateLimited {
                        // 实测约 160 次/分会被掐，窗口长度未知 → 降速 + 退避后重试同一本
                        steadyDelay = steadyDelay == 0 ? 0.6 : min(2.0, steadyDelay + 0.4)
                        attempt += 1
                        if attempt > 6 { throw RateLimited() }
                        Thread.sleep(forTimeInterval: 20)
                    }
                }
                if useCache && done % 50 == 0 { saveCache(cache) }
            }
            done += 1
            progress?(done, rawBooks.count)

            // 契约差异照实处理：微读偶尔**不返回** progress 字段（实测 4/407），
            // 那是「没有记录」= nil，不是 0（0 是「读了但还在 0%」）。
            let pct = rec?["progress"] as? Int
            let finished = (raw["finishReading"] as? Int) == 1 || pct == 100
            let finishTime = rec?["finishTime"] as? Int

            records.append(BookRecord(
                assetId: "weread-" + bookId,
                title: (raw["title"] as? String) ?? "（无书名）",
                author: raw["author"] as? String,
                // 原样保留「一级-二级」（契约里 genre 就是归类前的原值）。
                // 领域只取一级这件事交给 DomainGrouper——它知道来源，
                // 而 Apple 侧有 "Self-Help" 这种自带连字符的类目，不能盲切。
                genre: raw["category"] as? String,
                language: nil,
                pageCount: nil,          // 契约里是页数；wordCount 单位不同，不冒充
                readingProgress: pct.map { Double($0) / 100.0 },
                isFinished: finished,
                dateFinished: finishTime.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                lastEngagedAt: readUpdateTime.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                rating: 0,               // newRating 是公开评分，不是个人评分
                highlightCount: noteCount[bookId] ?? 0,
                contentType: 0,
                source: "weread",
                path: nil
            ))
        }
        if useCache { saveCache(cache) }

        var library = DomainGrouper.assemble(records)
        library.source = "微信读书 (WeRead Agent Gateway)"
        return library
    }

    /// `经济理财-商业` → `经济理财`。领域只取一级（微读的二级有 65 个，
    /// 直接当领域会长出 65 个球），但**原值必须留着**——二级是真实信息，
    /// 面板分组、以后做层级切换都要用。
    static func topCategory(_ raw: String?) -> String? {
        guard let raw, !raw.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        for sep in ["-", "－", "—", "–"] {
            if let r = raw.range(of: sep) {
                let head = String(raw[raw.startIndex..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                if !head.isEmpty { return head }
            }
        }
        return raw
    }
}
