#!/usr/bin/env python3
"""校验 bookkit dump 的输出。

每一行断言都对应 Scripts/make-fixture.sh 里精心埋的一个坑。
这个脚本的存在意义是：把「Apple Books schema 是这样」的**假设**变成
会在回归时立刻报警的**事实**。
"""

import json
import sys

failures: list[str] = []
checks = 0


def check(label: str, actual, expected) -> None:
    global checks
    checks += 1
    if actual != expected:
        failures.append(f"{label}\n      期望: {expected!r}\n      实际: {actual!r}")


def main() -> int:
    lib = json.load(sys.stdin)

    check("version", lib["version"], 1)
    check("source", lib["source"], "Apple Books (BKLibrary)")

    books = {b["assetId"]: b for b in lib["books"]}
    domains = {d["id"]: d for d in lib["domains"]}

    # ── 丛书容器行必须被排除 ──────────────────────────────────
    check("丛书容器行(ZCONTENTTYPE=5)被排除", "series-container" in books, False)
    check("没有书名是丛书容器的条目",
          any(b["title"] == "某套丛书" for b in lib["books"]), False)

    # ── epoch 换算 ────────────────────────────────────────────
    check("已读完日期按 2001 纪元正确换算",
          books["book-computers"]["finishedAt"], "2026-05-16")
    check("ZDATEFINISHED=0 输出 null 而不是 2001-01-01",
          books["book-zero-date"]["finishedAt"], None)

    # ── nullable 布尔 ─────────────────────────────────────────
    check("ZISFINISHED=NULL 视为未读完",
          books["book-reading"]["isFinished"], False)
    check("ZISFINISHED=0 视为未读完",
          books["book-explicit-zero"]["isFinished"], False)
    check("ZISFINISHED=1 视为已读完",
          books["book-zero-date"]["isFinished"], True)

    # ── 进度语义 ──────────────────────────────────────────────
    check("未打开的书 progress 是 null（不是 0）",
          books["book-unread"]["progress"], None)
    check("进度 0.0 保持 0.0", books["book-zero"]["progress"], 0.0)
    check("进度 1.5 被夹到 1.0", books["book-clamp"]["progress"], 1.0)

    # ── 缺列与空值降级 ────────────────────────────────────────
    check("ZTITLE 为空时回退到 ZSORTTITLE",
          books["book-sorttitle"]["title"], "只有排序标题的书")
    check("作者为空输出 null", books["book-unread"]["author"], None)
    check("含 HTML 标签的书名原样保留（转义是渲染层的事）",
          books["book-xss"]["title"], "</script><script>alert(1)</script>")

    # ── 领域归类 ──────────────────────────────────────────────
    check("Computers 映射为技术与工程",
          domains[books["book-computers"]["domainId"]]["name"], "技术与工程")
    check("Technology & Engineering 合并进同一领域",
          books["book-tech-eng"]["domainId"], books["book-computers"]["domainId"])
    check("未映射的类目原样保留",
          domains[books["book-unknown-genre"]["domainId"]]["name"], "Bagua Studies")
    check("无类目落到未分类",
          domains[books["book-unread"]["domainId"]]["name"], "未分类")
    # genre 为 "Unknown" 这类占位串时必须当作「没有分类」，
    # 不能凭空造出一个叫 Unknown 的领域节点。
    check("占位分类 Unknown 落到未分类",
          domains[books["book-placeholder-genre"]["domainId"]]["name"], "未分类")
    check("图谱里不存在 Unknown 领域",
          all(d["name"].lower() != "unknown" for d in lib["domains"]), True)
    check("Fiction 映射为文学小说",
          domains[books["book-reading"]["domainId"]]["name"], "文学小说")

    # ── 划线计数（跨库 join + 软删除过滤）────────────────────
    check("book-computers 划线数", books["book-computers"]["highlightCount"], 3)
    check("已软删除的划线不计入", books["book-reading"]["highlightCount"], 2)
    check("只有笔记没有划线选区的不计入",
          books["book-unread"]["highlightCount"], 0)

    # ── 统计口径 ──────────────────────────────────────────────
    s = lib["stats"]
    check("总数", s["total"], 17)
    check("已读完", s["finished"], 2)
    check("在读（有进度且未读完）", s["reading"], 12)
    check("未读（含进度为 0 的）", s["unread"], 3)
    check("在读 + 已读完 + 未读 = 总数",
          s["finished"] + s["reading"] + s["unread"], s["total"])
    check("划线总数", s["highlights"], 5)

    # ── 领域聚合 ──────────────────────────────────────────────
    check("领域数量", len(lib["domains"]), 10)
    check("最大的领域排在最前", lib["domains"][0]["name"], "未分类")
    check("最大领域书籍数", lib["domains"][0]["bookCount"], 6)
    # 指名道姓盯住技术与工程：它曾经因为「白名单顺序写反」从 3 本掉到 2 本
    tech = next(d for d in lib["domains"] if d["name"] == "技术与工程")
    check("技术与工程书籍数（Computers 与 Technology & Engineering 要合并）", tech["bookCount"], 3)
    check("领域内已读完计数", tech["finishedCount"], 1)
    check("领域内在读计数", tech["readingCount"], 1)
    check("领域内划线条数", tech["highlights"], 3)
    check("所有书都指向存在的领域",
          all(b["domainId"] in domains for b in lib["books"]), True)
    check("领域书籍数之和 = 总数",
          sum(d["bookCount"] for d in lib["domains"]), s["total"])
    check("领域划线条数之和 = 划线总数",
          sum(d["highlights"] for d in lib["domains"]), s["highlights"])
    check("领域已读完之和 = 已读完总数",
          sum(d["finishedCount"] for d in lib["domains"]), s["finished"])

    # ── genre 本身不是分类时的兜底──────────
    # 侧载 epub 的 dc:subject 经常被塞进整段描述、版权页引用、书名或账号。
    junk = {
        "book-genre-desc": "超过分类长度的书籍描述",
        "book-genre-colophon": "版权页引用（含「著」「出版社」「年月日」）",
        "book-genre-title": "genre 就是书名",
        "book-genre-ebook": "无信息量的 E-Book",
    }
    names = {d["name"] for d in lib["domains"]}
    for asset, why in junk.items():
        check(f"genre 是{why}时必须落到「未分类」",
              domains[books[asset]["domainId"]]["name"], "未分类")
    check("这些脏值一个都不许变成领域名",
          names.isdisjoint({
              "沿海村落的居民记录潮汐、修缮木桥，并用手绘地图记录岛屿上每一条小路的变化，供后来的旅人参考。",
              "甲著.星湖.云舟出版社,2010.07.",
              "海岸与潮汐", "E-Book",
          }), True)
    check("Apple 侧带连字符的真类目不许被当层级切开（Self-Help ≠ Self）",
          domains[books["book-sorttitle"]["domainId"]]["name"], "自我提升")
    check("冷门但真实的学科必须保留（不许误杀）",
          "Bagua Studies" in names, True)
    check("书名包含 genre 时不许误杀（《经济学原理》的 genre「经济学」是真分类）",
          domains[books["book-genre-substring"]["domainId"]]["name"], "经济学")

    # ── 报告 ──────────────────────────────────────────────────
    if failures:
        print(f"\n✗ {len(failures)}/{checks} 项断言失败：\n", file=sys.stderr)
        for f in failures:
            print(f"  ✗ {f}", file=sys.stderr)
        return 1

    print(f"  ✓ {checks} 项断言全部通过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
