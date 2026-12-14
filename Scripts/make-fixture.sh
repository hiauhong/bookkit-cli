#!/usr/bin/env bash
#
# 造一个「长得像 Apple Books」的合成书库，用来在没有完全磁盘访问权限的
# 情况下完整测试抽取层。
#
# 这个脚本的价值在于：它把我们从逆向资料里读来的 schema 假设**变成可执行的断言**。
# epoch 偏移、nullable 布尔、丛书容器行、WAL 边车——每一条都是猜错就静默出脏数据的地方。
#
# 用法：make-fixture.sh <目标目录> [--with-wal]
#   --with-wal  额外制造「数据只在 WAL 里、主库文件里没有」的场景，
#               用于验证 WAL 安全复制真的有效。

set -euo pipefail

DEST="${1:?用法: make-fixture.sh <目标目录> [--with-wal]}"
WITH_WAL="${2:-}"

DOCS="$DEST/Documents"
BK_DIR="$DOCS/BKLibrary"
ANN_DIR="$DOCS/AEAnnotation"
mkdir -p "$BK_DIR" "$ANN_DIR"

BK_DB="$BK_DIR/BKLibrary-1-091020131601.sqlite"
ANN_DB="$ANN_DIR/AEAnnotation_v10312011_1727_local.sqlite"

rm -f "$BK_DB" "$BK_DB-wal" "$BK_DB-shm" "$ANN_DB"

# Core Data 从 2001-01-01 起算秒数；这里用真实日期反推，避免手算错。
core_date() {
    local unix
    unix="$(date -j -u -f "%Y-%m-%d" "$1" "+%s")"
    echo $((unix - 978307200))
}

D_FINISHED="$(core_date 2026-05-16)"
D_ENGAGED="$(core_date 2026-09-01)"

# 表结构复刻 Core Data 的命名约定：Z 前缀、Z_PK 主键、Z_ENT/Z_OPT。
# 故意**不建** ZSERIESID / ZDURATION 等列，用来验证 bookkit 的缺列降级路径。
sqlite3 "$BK_DB" <<SQL
CREATE TABLE ZBKLIBRARYASSET (
    Z_PK INTEGER PRIMARY KEY,
    Z_ENT INTEGER,
    Z_OPT INTEGER,
    ZASSETID VARCHAR,
    ZTITLE VARCHAR,
    ZSORTTITLE VARCHAR,
    ZAUTHOR VARCHAR,
    ZGENRE VARCHAR,
    ZLANGUAGE VARCHAR,
    ZPAGECOUNT INTEGER,
    ZREADINGPROGRESS FLOAT,
    ZISFINISHED INTEGER,
    ZDATEFINISHED TIMESTAMP,
    ZLASTENGAGEDDATE TIMESTAMP,
    ZRATING INTEGER,
    ZCONTENTTYPE INTEGER
);

-- 1. 读完的技术书：映射类目 + 完整元数据 + 高评分
INSERT INTO ZBKLIBRARYASSET VALUES
 (1,1,1,'book-computers','代码大全','代码大全','Steve McConnell','Computers','en',880,
  1.0, 1, $D_FINISHED, $D_ENGAGED, 5, 1);

-- 2. 在读的小说：进度 0.42，ZISFINISHED 为 NULL（不是 0）
INSERT INTO ZBKLIBRARYASSET VALUES
 (2,1,1,'book-reading','The Midnight Library','Midnight Library','Matt Haig','Fiction','en',304,
  0.42, NULL, NULL, $D_ENGAGED, 0, 1);

-- 3. 从未打开：genre/author/progress 全空 → 必须落到「未分类」
INSERT INTO ZBKLIBRARYASSET VALUES
 (3,1,1,'book-unread','床底下的书',NULL,NULL,NULL,NULL,NULL,
  NULL, NULL, NULL, NULL, NULL, 1);

-- 4. 刚打开还没读：进度恰好 0 → 按定义算「未读」而不是「在读」
INSERT INTO ZBKLIBRARYASSET VALUES
 (4,1,1,'book-zero','刚点开的书','刚点开的书','某作者','Computers','zh',200,
  0.0, NULL, NULL, $D_ENGAGED, 0, 1);

-- 5. 丛书容器行（ZCONTENTTYPE=5）：不是真书，聚合时必须排除
INSERT INTO ZBKLIBRARYASSET VALUES
 (5,1,1,'series-container','某套丛书','某套丛书',NULL,'Fiction',NULL,NULL,
  NULL, NULL, NULL, NULL, NULL, 5);

-- 6. 映射表里没有的类目：原样保留，不擅自归类
INSERT INTO ZBKLIBRARYASSET VALUES
 (6,1,1,'book-unknown-genre','冷门领域研究','冷门领域研究','某学者','Bagua Studies','zh',150,
  0.7, NULL, NULL, $D_ENGAGED, 0, 1);

-- 7. 已读完但 ZDATEFINISHED=0：必须输出 null，不能变成 2001-01-01
INSERT INTO ZBKLIBRARYASSET VALUES
 (7,1,1,'book-zero-date','没有完成日期的书','没有完成日期的书','某作者','History','zh',300,
  1.0, 1, 0, $D_ENGAGED, 3, 1);

-- 8. ZTITLE 为空、只有 ZSORTTITLE：必须回退到 ZSORTTITLE 而不是丢掉这本书
INSERT INTO ZBKLIBRARYASSET VALUES
 (8,1,1,'book-sorttitle',NULL,'只有排序标题的书','某作者','Self-Help','zh',120,
  0.25, NULL, NULL, NULL, 0, 1);

-- 9. 进度越界 1.5：必须被夹到 1.0
INSERT INTO ZBKLIBRARYASSET VALUES
 (9,1,1,'book-clamp','进度越界的书','进度越界的书','某作者','Science','en',100,
  1.5, NULL, NULL, NULL, 0, 1);

-- 10. ZISFINISHED=0 显式零值：不能被当成「已读完」（Core Data 里 0 和 NULL 都会出现）
INSERT INTO ZBKLIBRARYASSET VALUES
 (10,1,1,'book-explicit-zero','显式零标记的书','显式零标记的书','某作者','Business & Economics','en',260,
  0.3, 0, NULL, $D_ENGAGED, 0, 1);

-- 11. 所属领域的原始类目需要合并：应和 book-computers 落到同一领域
INSERT INTO ZBKLIBRARYASSET VALUES
 (11,1,1,'book-tech-eng','工程学导论','工程学导论','某作者','Technology & Engineering','en',400,
  0.6, NULL, NULL, NULL, 0, 1);

-- 13. genre 是一整段书籍描述。
--     它不是一个分类，必须落到「未分类」，不能自己长出一个领域。
INSERT INTO ZBKLIBRARYASSET VALUES
 (101,1,1,'book-genre-desc','群岛旅行手记','群岛旅行手记','作者甲','沿海村落的居民记录潮汐、修缮木桥，并用手绘地图记录岛屿上每一条小路的变化，供后来的旅人参考。','zh',320,
  0.4, NULL, NULL, $D_ENGAGED, 0, 1);

-- 14. genre 是整行版权页引用，而且把书名整段包在里面。
INSERT INTO ZBKLIBRARYASSET VALUES
 (102,1,1,'book-genre-colophon','星湖（完整版）','星湖','甲','甲著.星湖.云舟出版社,2010.07.','zh',420,
  0.5, NULL, NULL, $D_ENGAGED, 0, 1);

-- 15. genre 就是书名本身（短，长度判据抓不到，只能靠书名比对）。
INSERT INTO ZBKLIBRARYASSET VALUES
 (103,1,1,'book-genre-title','海岸与潮汐','海岸与潮汐','作者乙','海岸与潮汐','zh',180,
  0.3, NULL, NULL, $D_ENGAGED, 0, 1);

-- 16. genre 是无信息量的容器标签。
INSERT INTO ZBKLIBRARYASSET VALUES
 (104,1,1,'book-genre-ebook','平原手记第一卷','平原手记第一卷','某作者','E-Book','zh',260,
  0.2, NULL, NULL, $D_ENGAGED, 0, 1);

-- 17. 反向对照：genre 是书名的**子串**时不许误杀。
--     《经济学原理》的 genre「经济学」是真分类，只有「genre 包含书名」才算脏。
INSERT INTO ZBKLIBRARYASSET VALUES
 (105,1,1,'book-genre-substring','经济学原理','经济学原理','曼昆','经济学','zh',700,
  0.8, NULL, NULL, $D_ENGAGED, 0, 1);

-- 12. 书名里塞 HTML/JS：验证注入到单文件 HTML 时被正确转义。
--     真实场景就是「某本书的标题碰巧含尖括号」，不转义会把页面整个搞崩。
INSERT INTO ZBKLIBRARYASSET VALUES
 (12,1,1,'book-xss','</script><script>alert(1)</script>',
  'xss','某作者','Poetry','zh',50, 0.5, NULL, NULL, NULL, 0, 1);

-- 13. genre 是占位串 "Unknown"：必须当「没有分类」处理并落到未分类，
--     而不是在图谱里凭空造出一个叫 "Unknown" 的领域节点。
INSERT INTO ZBKLIBRARYASSET VALUES
 (13,1,1,'book-placeholder-genre','占位分类的书','占位分类的书','某作者','Unknown','en',180,
  NULL, NULL, NULL, NULL, 0, 1);
SQL

sqlite3 "$ANN_DB" <<'SQL'
CREATE TABLE ZAEANNOTATION (
    Z_PK INTEGER PRIMARY KEY,
    ZANNOTATIONASSETID VARCHAR,
    ZANNOTATIONSELECTEDTEXT VARCHAR,
    ZANNOTATIONNOTE VARCHAR,
    ZANNOTATIONDELETED INTEGER
);

-- book-computers：3 条有效划线
INSERT INTO ZAEANNOTATION VALUES (1,'book-computers','划线的文字一',NULL,0);
INSERT INTO ZAEANNOTATION VALUES (2,'book-computers','划线的文字二',NULL,0);
INSERT INTO ZAEANNOTATION VALUES (3,'book-computers','划线的文字三','我的批注',0);

-- book-reading：2 条有效 + 1 条已删除 → 计数必须是 2，不是 3
INSERT INTO ZAEANNOTATION VALUES (4,'book-reading','有效划线',NULL,0);
INSERT INTO ZAEANNOTATION VALUES (5,'book-reading','另一条有效划线',NULL,NULL);
INSERT INTO ZAEANNOTATION VALUES (6,'book-reading','这条被删了',NULL,1);

-- 只有笔记、没有划线选区的行：不计入 highlightCount
INSERT INTO ZAEANNOTATION VALUES (7,'book-unread',NULL,'只有笔记没有划线',0);
SQL

# ─────────────────────────────────────────────────────────────
# WAL 场景：制造「数据只在 -wal 里，主 .sqlite 文件里根本没有」
#
# 做法：另起一个 sqlite3 进程，打开 WAL 模式、关掉自动 checkpoint，
# 插入一行后**卡住不退**（管道另一端在 sleep），此时 WAL 持有未落盘的页。
# 我们在这个窗口内复制文件——这正是 bookkit 在真实环境会遇到的状态。
# ─────────────────────────────────────────────────────────────
if [[ "$WITH_WAL" == "--with-wal" ]]; then
    (
        printf 'PRAGMA journal_mode=WAL;\n'
        printf 'PRAGMA wal_autocheckpoint=0;\n'
        printf "INSERT INTO ZBKLIBRARYASSET VALUES (99,1,1,'book-in-wal','只在WAL里的书','只在WAL里的书','某作者','Poetry','zh',64,0.99,NULL,NULL,NULL,0,1);\n"
        sleep 8
        printf '.exit\n'
    ) | sqlite3 "$BK_DB" >/dev/null 2>&1 &
    WRITER_PID=$!

    # 等 WAL 文件真正出现且有内容
    for _ in $(seq 1 40); do
        [[ -s "$BK_DB-wal" ]] && break
        sleep 0.1
    done

    if [[ ! -s "$BK_DB-wal" ]]; then
        echo "错误：没能制造出非空的 WAL 边车文件" >&2
        kill "$WRITER_PID" 2>/dev/null || true
        exit 1
    fi

    # 在这个瞬间把三件套一起快照出去
    SNAP="$DEST/snapshot"
    mkdir -p "$SNAP/BKLibrary"
    cp "$BK_DB" "$SNAP/BKLibrary/"
    cp "$BK_DB-wal" "$SNAP/BKLibrary/"
    [[ -f "$BK_DB-shm" ]] && cp "$BK_DB-shm" "$SNAP/BKLibrary/"

    # 主库文件单独复制一份，用来证明「只读主库会丢数据」
    mkdir -p "$DEST/main-only/BKLibrary"
    cp "$BK_DB" "$DEST/main-only/BKLibrary/"

    kill "$WRITER_PID" 2>/dev/null || true
    wait "$WRITER_PID" 2>/dev/null || true
    echo "已生成 WAL 快照：$SNAP"
fi

echo "合成书库已生成：$DOCS"
