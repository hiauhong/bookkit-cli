# `library.json` 数据契约

这是 `bookkit dump` 的 JSON 输出格式。每次导出一个来源，书籍记录的 `source` 为 `apple` 或 `weread`。
CLI 会生成领域和统计值，书籍的 `path` 为 `null`。下游工具可以合并多个来源或补充分类路径、
关系及概念标签。示例中的 `both` 等扩展值仅适用于下游加工后的文件。

```json
{
  "version": 1,
  "generatedAt": "2026-09-17T12:00:00Z",
  "source": "Apple Books (BKLibrary)",
  "stats": {
    "total": 213, "finished": 47, "reading": 31, "unread": 135, "highlights": 1284
  },
  "domains": [
    { "id": "d:技术与工程", "name": "技术与工程",
      "bookCount": 42, "finishedCount": 11, "readingCount": 8, "highlights": 512 }
  ],
  "books": [
    {
      "assetId": "epub-abc123",
      "title": "书名",
      "author": "作者",
      "domainId": "d:技术与工程",
      "progress": 0.42,
      "isFinished": false,
      "finishedAt": "2026-05-16",
      "lastEngagedAt": "2026-06-01",
      "pageCount": 320,
      "rating": 4,
      "highlightCount": 12,
      "language": "zh",
      "source": "apple",
      "path": ["商业与经济", "投资理财"],
      "genre": "Computers",
      "contentType": 1
    }
  ],
  "relations": [
    { "source": "epub-abc123", "target": "d:技术与工程",
      "kind": "bridge", "note": "产品决策要靠设计语言落地" }
  ]
}
```

## 规则

- **日期一律是 `yyyy-MM-dd` 字符串**（UTC），不是时间戳。消费端不处理时区。
- **`null` 是「无值」的唯一表示**，键不会被省略。
  为此 `Library.Book` 手写了 `encode(to:)`：编译器合成的实现对 Optional
  用 `encodeIfPresent`，nil 时会把键整个删掉，于是「缺失」和「null」变成
  两种形态表示同一件事，消费端被迫写 `undefined || null` 的判断。
- **`progress` 为 `null` ≠ `progress` 为 `0`。**
  null = Apple 没有这本书的进度记录；0 = 打开了但没读。
  渲染都按未读处理，但语义不同，不要在数据层合并。
- **`rating` 为 `0` 表示未评分**，不是「零颗星」。
- **`domainId` 一定能在 `domains` 里找到**（抽取层保证）。
  但渲染层仍要防御：找不到就并入「未分类」，**且要复用已有的同名领域节点**，
  不要为每个未知 id 新建一个同名的「未分类」——那会在图上出现多个同名节点。
- **`source` 是每本书的来源**：`"apple"` / `"weread"` / `"both"`
  （合并时同名书两端都有）。渲染层用它做「按来源筛选」；
  **只有一个来源时不该显示那组筛选**——不在图里的维度不要向用户承诺。
  老产物没有这个键（`null`）时，渲染层按 `assetId` 前缀兜底
  （Apple 侧 `epub-`/`pdf-`，微读侧 `weread-`），否则旧 JSON 会整体落到
  「无来源」而让来源筛选消失。
- **`path` 是分类路径**（根 → 叶的名字），由 `--taxonomy` 注入；没有就是 `null`，
  渲染层退回按 `domainId` 的单层分类。**深度不固定** —— 渲染层不认识「一级/二级」，
  只认「有没有更深一层」。领域层（`domains`）也随之换成 taxonomy 的顶层：
  给了 taxonomy，分类的唯一真相就是它，不能一半来自 genre、一半来自 taxonomy。
- `genre` 与 `contentType` 是抽取层的诊断字段（领域归类前的原始值、
  Core Data 的行类型），渲染层可以忽略。
- `books` 不含丛书容器行（`contentType = 5`）。
- **`stats` / `domains` 的聚合值由抽取层算好**，渲染层不重算——
  否则两处口径迟早会漂移。渲染层只用 `domains[].bookCount` 之类的展示值。

## `relations`：概念关联边（可选）

层级线（`domains[].id` ← `books[].domainId`）表达的是**归属**；`relations`
表达的是**知识**：跨领域的桥、读序、互补或对立的视角。两者在图上必须一眼分得开——
实线 = 属于，**虚线 = 相关**。

- **可选字段，当前恒缺席**：`bookkit graph` 目前不产出它（领域归类是确定性的，
  关联是判断性的）。存在时渲染层才画虚线，并且只有此时才显示那条图例。
- **端点可以是书的 `assetId`，也可以是领域的 `id`**。
  解析不到的端点**整条丢弃**，绝不因为一条坏数据让整张图崩掉。
- `kind` 是自由字符串（`bridge` / `same-thread` / `counterpart` / `prereq` …）。
  渲染层**不解释**它，只作语义标注；`note` 供 tooltip 与人工审计。
- **关联边只准轻轻牵引**：静止长度取两端初始距离的比例，强度压到 `0.04` 量级。
  关联线一强，N 个挂在同一中心上的节点必然排成薄壳（fill 0.37 → 0.03，
  「串珠」观感）。`Scripts/verify-graph-physics.js` 会**注入一组关联边**后
  重新断言径向填充度 `fill >= 0.25`——示例数据里本来没有 `relations`，
  不加这一遍的话整条路径都是空转，全绿也证明不了任何事。

## 统计口径

| 字段 | 定义 |
|---|---|
| `finished` | `isFinished === true` |
| `reading` | 未读完，**且 `progress > 0`** |
| `unread` | 其余（含 `progress` 为 `null` 或 `0` 的） |
| `highlights` | 所有书 `highlightCount` 之和 |

恒等式：`finished + reading + unread === total`。
`Scripts/verify-dump.py` 断言了这条，也断言了各领域聚合之和等于总数。

注意 `progress = 0` 归入 **`unread`**（「刚点开但一页没读」仍然算没读），
这是有意的口径选择。

## 透明度公式

渲染层把 `progress` 映射成图书节点的不透明度。**这是产品的核心机制**：

```js
MIN_OPACITY = 0.12
opacity = isFinished
        ? 1.0
        : MIN_OPACITY + (1 - MIN_OPACITY) * clamp(progress ?? 0, 0, 1)
```

下限不能是 0：完全透明等于节点消失，用户会以为那本书不在图里。
