# Apple Books 数据模型（实测）

这份文档记录 bookkit 依赖的 Apple Books 数据模型，以及**踩过的坑**。
数据模型部分来自公开的逆向资料（[The Apple Books data model][ref]，2026-06），
坑的部分来自本项目自己的实测。

[ref]: https://dev.to/kaleman15/the-apple-books-data-model-1f8h

> ⚠️ 这些是 Apple 的私有 schema，随 macOS 版本变化。**任何写死的表名或列名
> 都会在某个系统版本上炸掉**，所以 `BooksLibrary` 一律先探测再查询，缺列就降级。

## 存储位置

```
~/Library/Containers/com.apple.iBooksX/Data/Documents/
├── BKLibrary/
│   └── BKLibrary-1-091020131601.sqlite           # 书库：一本书一行
├── AEAnnotation/
│   └── AEAnnotation_v10312011_1727_local.sqlite  # 划线、笔记
└── BCRecentlyOpenedBooksDB/
    └── BCRecentlyOpenedBooksDB.sqlite            # 打开事件
```

文件名里的数字后缀**跨安装不固定**，只能按前缀匹配
（`BKLibrary-1-`），不能硬编码完整文件名。

整个目录受 **TCC 保护**：没有「完全磁盘访问权限」时，
`ls` 就返回 `Operation not permitted`，连文件是否存在都看不出来。

## Core Data 约定

表名列名全大写、带 `Z` 前缀——这是 Core Data 的签名。由此带来三个必须处理的特性：

| 特性 | 后果 |
|---|---|
| 布尔列是 `1` / `NULL`（不是 1/0） | `WHERE ZISFINISHED = 0` 匹配不到任何行 |
| 时间戳是 **2001-01-01 纪元** | 读日期要 `+978307200` |
| 主键是 `Z_PK`，实体号是 `Z_ENT` | 关联靠业务列（`ZASSETID`），不是主键 |

`ZDATEFINISHED = 0` 之类的值表示「从未发生」。不加判断直接换算会得到
`2001-01-01`，看起来像一本 2001 年读完的书——必须当缺失。

## 书库主表 `ZBKLIBRARYASSET`

bookkit 实际用到的列：

| 列 | 含义 |
|---|---|
| `ZASSETID` | 稳定标识，整个模型的 join key |
| `ZTITLE` / `ZSORTTITLE` | 书名。**`ZTITLE` 可能为 NULL**，要 COALESCE 回退 |
| `ZAUTHOR` / `ZSORTAUTHOR` | 作者 |
| `ZGENRE` | 类目（BISAC 风格），图谱「领域」的输入 |
| `ZLANGUAGE` | 语言 |
| `ZPAGECOUNT` | 页数 |
| `ZREADINGPROGRESS` | **0–1 浮点，图谱透明度的直接来源** |
| `ZISFINISHED` | 读完标记，`1` 或 `NULL` |
| `ZDATEFINISHED` | 读完时间 |
| `ZLASTENGAGEDDATE` | 最后互动时间（旧版本可能是 `ZLASTOPENDATE`） |
| `ZRATING` | 星级，`0` 表示未评分 |
| `ZCONTENTTYPE` | 行类型，**`5` = 丛书容器行，不是书** |

老版本 macOS 上这张表叫 `ZBOOK`。`BooksLibrary` 两个都探测。

### `ZCONTENTTYPE = 5` 必须排除

每套丛书在**同一张表里**额外占一行，存丛书的名称和元数据，但本身不是可读的书。
任何计数、聚合、图谱节点都要排除它，否则每套丛书多算一本。

```sql
-- 注意 IS NULL：ZCONTENTTYPE 可能为空，`<> 5` 会把空值一起丢掉
WHERE ZCONTENTTYPE IS NULL OR ZCONTENTTYPE <> 5
```

## 划线 `ZAEANNOTATION`

在**另一个数据库文件**里，靠 `ZANNOTATIONASSETID → ZASSETID` 关联
（注意不是 `ZEPUBID`）。

| 列 | 含义 |
|---|---|
| `ZANNOTATIONASSETID` | 外键，指向 `ZASSETID` |
| `ZANNOTATIONSELECTEDTEXT` | 划线文字 |
| `ZANNOTATIONNOTE` | 附注 |
| `ZANNOTATIONSTYLE` | 划线颜色 0–5 |
| `ZANNOTATIONDELETED` | 软删除标记 |

bookkit 只用它统计每本书的划线数（作为节点权重的增强信息）。
读不到这个库时**静默降级为 0**——划线属于增强信息，不该让整条管道失败。

## 读不到的东西

**阅读时长无法重建。** `BCRecentlyOpenedBooksDB.ZBCASSETREADINGSESSION` 有
`ZTIMEOPENED` / `ZTIMECLOSED`，看起来像阅读时长，但**不是**：每次会话只有几秒
（那是「打开」这个动作本身），而且只保留最近几条。
所以只能得到「某天打开过」这个信号，得不到「读了多久」。

## WAL 与权限：两条实测纪律

### 1. 必须三件套一起复制

Books 以 WAL 模式持有这些库，最近的写入可能还在 `-wal` 里没 checkpoint 进主库。
直接打开原库有读到旧数据、甚至撞锁的风险。

```swift
// 复制 .sqlite / -wal / -shm 三个文件到临时目录，再打开副本
try BooksLibrary.copyForReading(source, into: scratch)
```

`Scripts/smoke-test.sh` 第 4 步用一个真实的 WAL 场景验证这条：
在另一个进程持有未 checkpoint 写入的窗口内复制文件，断言那本书读得到；
**并且**用「只复制主库」做对照组，断言那本书读不到——
后者证明前者的通过不是碰巧。

### 2. 副本要用读写模式打开

这是反直觉但必须的一条。WAL 模式的库在缺少 `-shm` 时，
**只读连接根本建立不起来**（`unable to open database file`）。
而 Apple Books 被正常关闭后正好是这个状态：边车文件已被 checkpoint 删除。

也就是说，一个「老老实实只读打开」的实现，会在真实环境里**完全不可用**，
只在我们的合成测试里通过。

```swift
// 副本 + query_only：语义上只读，但不会撞上 WAL 只读连接的坑
sqlite3_open_v2(path, &h, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil)
sqlite3_exec(h, "PRAGMA query_only = ON", nil, nil, nil)
```

## TCC 授权对象

Apple Books 走的是**完全磁盘访问权限**（`kTCCServiceSystemPolicyAllFiles`），
这个权限**可以按路径授权裸二进制**——所以 bookkit 编译成单个自包含二进制，
用户只需给它一个文件授权，不必把全盘访问权交给整个 node/python 解释器。

（对照：EventKit 的提醒事项权限 `kTCCServiceReminders` **只能**落在有 bundle id
的 App 上，按路径授权裸二进制无效。
两者机制不同，不要混淆。）
