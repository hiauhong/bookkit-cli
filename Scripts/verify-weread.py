#!/usr/bin/env python3
"""微信读书抽取层断言（离线，不联网）。

跑的是**真二进制**：`bookkit dump --source weread`，回包来自
`fixtures/weread-responses.json`（由 BOOKKIT_WEREAD_FIXTURE 注入）。
每条断言都对应真机上实测到的一个坑——猜测不进测试就等于没有验证过。

用法：verify-weread.py <bookkit 二进制>
"""

import json
import os
import pathlib
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
FIXTURE = ROOT / "fixtures/weread-responses.json"


def dump(binary: str, source: str) -> dict:
    env = dict(os.environ)
    env["BOOKKIT_WEREAD_FIXTURE"] = str(FIXTURE)
    cmd = [binary, "dump", "--source", source]
    proc = subprocess.run(cmd, capture_output=True, text=True, env=env)
    if proc.returncode != 0:
        raise SystemExit(f"bookkit dump --source {source} 失败（{proc.returncode}）：\n{proc.stderr}")
    return json.loads(proc.stdout)


def main() -> int:
    if len(sys.argv) < 2:
        print("用法: verify-weread.py <bookkit 二进制>", file=sys.stderr)
        return 2
    binary = sys.argv[1]

    lib = dump(binary, "weread")
    books = {b["title"]: b for b in lib["books"]}
    domains = {d["name"]: d for d in lib["domains"]}
    failures: list[str] = []

    def check(label, ok, detail=""):
        if not ok:
            failures.append(f"{label}\n      {detail}")

    # 1. 契约：顶层 source 必须写明是微读；每本书也要带 source（渲染层按来源筛选要用）
    check("顶层 source 必须是微信读书", lib["source"].startswith("微信读书"), f"实际 {lib['source']!r}")
    check("每本书都要带 source=weread", all(b.get("source") == "weread" for b in lib["books"]),
          f"取值：{sorted({b.get('source') for b in lib['books']})}")

    # 2. progress 是 0-100 的整数，**1 就是 1%，不是 100%**
    check("progress=1 必须归一化成 0.01", books["商业书"]["progress"] == 0.01,
          f"实际 {books['商业书']['progress']}（把 1 当成 100% 是这个接口最经典的坑）")

    # 3. 回包里没有 progress 字段 = 「没有记录」= null，不是 0
    check("网关没给 progress 时必须是 null（不是 0）",
          books["没有进度记录"]["progress"] is None,
          f"实际 {books['没有进度记录']['progress']!r}")

    # 4. finishReading=1 而 progress=0（用户手动标读完）→ 必须算读完
    check("finishReading=1 但 progress=0 必须算已读完",
          books["手动标读完"]["isFinished"] and books["手动标读完"]["progress"] == 0,
          f"isFinished={books['手动标读完']['isFinished']}, progress={books['手动标读完']['progress']}")

    # 5. finishTime 是 Unix 秒 → 契约要 yyyy-MM-dd
    check("finishTime 必须转成 yyyy-MM-dd", books["管理书"]["finishedAt"] == "2023-11-14",
          f"实际 {books['管理书']['finishedAt']!r}")

    # 6a. genre 必须保留原始的「一级-二级」，二级是真实信息（面板分组要用）
    check("genre 必须保留完整的两级分类",
          books["商业书"]["genre"] == "经济理财-商业",
          f"实际 {books['商业书']['genre']!r}（被截成一级就丢掉了二级信息）")
    # 6. 二级分类折成一级分类当领域
    check("二级分类必须折成一级领域", "经济理财" in domains and "经济理财-商业" not in domains,
          f"领域：{sorted(domains)}")
    check("一级领域按书量聚合", domains["经济理财"]["bookCount"] == 2,
          f"经济理财 {domains['经济理财']['bookCount']} 本")
    check("空分类必须落到未分类", "未分类" in domains and domains["未分类"]["bookCount"] == 1,
          f"领域：{sorted(domains)}")

    # 7. 笔记本分页：第二页的 noteCount 不能丢
    check("笔记本第二页的划线数也要拿到（hasMore 分页）",
          books["在读一半"]["highlightCount"] == 2,
          f"在读一半 highlightCount={books['在读一半']['highlightCount']}，应为 2（在第二页）")
    check("划线数与数据一致",
          books["商业书"]["highlightCount"] == 3 and books["管理书"]["highlightCount"] == 5,
          f"商业书 {books['商业书']['highlightCount']}，管理书 {books['管理书']['highlightCount']}")

    # 8. 三态互斥且加起来等于总数
    s = lib["stats"]
    check("已读+在读+未读必须等于总数",
          s["finished"] + s["reading"] + s["unread"] == s["total"],
          f"{s['finished']}+{s['reading']}+{s['unread']} != {s['total']}")
    check("统计口径正确（读完 2 / 在读 3 / 未读 1）",
          (s["finished"], s["reading"], s["unread"]) == (2, 3, 1) and s["total"] == 6,
          f"实际 {s}")

    if failures:
        print(f"\n✗ 微信读书抽取层断言失败（{len(failures)} 项）：\n", file=sys.stderr)
        for f in failures:
            print(f"  ✗ {f}\n", file=sys.stderr)
        return 1

    print(f"  ✓ 微信读书抽取层：{s['total']} 本 → {len(domains)} 个领域"
          f"（读完 {s['finished']} / 在读 {s['reading']} / 未读 {s['unread']}）")
    print("  ✓ progress 归一化（1 = 1%）、null≠0、手动标读完、二级分类折叠、笔记分页")
    return 0


if __name__ == "__main__":
    sys.exit(main())
