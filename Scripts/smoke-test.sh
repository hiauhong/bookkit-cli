#!/usr/bin/env bash
#
# 端到端冒烟测试：用合成书库跑通 doctor → dump 全链路。
#
# 不需要「完全磁盘访问权限」——这正是这个脚本的意义：
# 权限问题可以在授权之前就被解决，而不是等用户开完权限才发现 schema 理解错了。
#
# 覆盖的关键风险：
#   · 2001 纪元时间戳换算
#   · Core Data 的 nullable 布尔（1 / 0 / NULL 三种都要对）
#   · 丛书容器行（ZCONTENTTYPE=5）不能混进统计
#   · 缺列 / 缺表时的降级而不是崩溃
#   · **WAL 边车文件里未落盘的写入必须能读到**（只复制主库会丢数据）

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

if [[ -n "${BOOKKIT_BIN:-}" ]]; then
    BIN="$BOOKKIT_BIN"
elif [[ -x "$ROOT/.build/release/bookkit" ]]; then
    BIN="$ROOT/.build/release/bookkit"
elif [[ -x "$ROOT/.build/debug/bookkit" ]]; then
    BIN="$ROOT/.build/debug/bookkit"
else
    echo "找不到 bookkit 二进制，先跑 make build。" >&2
    exit 1
fi

echo "冒烟测试 — $BIN"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass() { printf '  ✓ %s\n' "$1"; }
fail() { printf '  ✗ %s\n' "$1" >&2; exit 1; }

# ─────────────────────────────────────────────────────────────
echo ""
echo "[1/4] 抽取层：合成书库 → library.json"
"$ROOT/Scripts/make-fixture.sh" "$TMP/clean" >/dev/null
"$BIN" dump --library-dir "$TMP/clean/Documents" > "$TMP/dump.json"
"$ROOT/Scripts/verify-dump.py" < "$TMP/dump.json"

# ─────────────────────────────────────────────────────────────
echo ""
echo "[2/4] doctor：诊断命令在合成库上必须报告就绪"
if "$BIN" doctor --library-dir "$TMP/clean/Documents" > "$TMP/doctor.txt" 2>&1; then
    pass "doctor 退出码 0"
else
    cat "$TMP/doctor.txt" >&2
    fail "doctor 报告未就绪"
fi
grep -Fq "就绪" "$TMP/doctor.txt" || fail "doctor 未给出就绪结论"
grep -Fq "WAL" "$TMP/doctor.txt" || true
grep -Fq "缺少关键列" "$TMP/doctor.txt" && fail "不该报告缺列（合成库列是齐的）"
pass "doctor 未误报缺列"

# doctor --json 必须输出合法 JSON，供 agent 消费。
# 这里断言的是**不变量**（doctor 报的图书数与 dump 实际产出的条数一致），
# 而不是写死一个数字：这两个数曾经不一致（doctor 报的是含丛书容器行的
# 原始行数），而「同一个工具两个口径」正是最该被钉住的那类问题。
"$BIN" doctor --json --library-dir "$TMP/clean/Documents" > "$TMP/doctor.json"
DUMP_TOTAL=$(python3 -c "import json; print(json.load(open('$TMP/dump.json'))['stats']['total'])")
python3 -c "
import json
d = json.load(open('$TMP/doctor.json'))
assert d['healthy'] is True, d
assert d['bookCount'] == $DUMP_TOTAL, f\"doctor 报 {d['bookCount']} 本，dump 实际产出 $DUMP_TOTAL 本\"
" || fail "doctor --json 输出不合法，或与 dump 口径不一致"
pass "doctor --json 合法，且与 dump 的图书数一致（$DUMP_TOTAL 本）"

# ─────────────────────────────────────────────────────────────
echo ""
echo "[3/4] 微信读书抽取层：官方网关回包（离线 fixture，不联网）"
# 回包来自 fixtures/weread-responses.json，用 BOOKKIT_WEREAD_FIXTURE 注入。
# 这一层全是「对第三方接口形状的猜测」，所以每条断言都对应真机上实测到的一个坑：
# progress=1 是 1% 而不是 100%、网关不给 progress 时是 null 而不是 0、
# finishReading=1 但 progress=0、二级分类要折成一级、笔记本要翻页。
"$ROOT/Scripts/verify-weread.py" "$BIN" \
    || fail "微信读书抽取层断言未通过"

# ─────────────────────────────────────────────────────────────
echo ""
echo "[4/4] WAL 边车文件：未落盘的写入必须能读到"
"$ROOT/Scripts/make-fixture.sh" "$TMP/wal" --with-wal >/dev/null

# 4a. 三件套齐全的快照 → 必须读到只在 WAL 里的书
"$BIN" dump --library-dir "$TMP/wal/snapshot" > "$TMP/wal-dump.json"
python3 -c "
import json
d = json.load(open('$TMP/wal-dump.json'))
ids = {b['assetId'] for b in d['books']}
assert 'book-in-wal' in ids, '三件套快照里读不到 WAL 中的书'
b = next(x for x in d['books'] if x['assetId']=='book-in-wal')
assert b['progress'] == 0.99, b
" || fail "WAL 三件套快照读取失败"
pass "读取到只存在于 WAL 边车文件里的书（进度 0.99）"

# 4b. 只有主库文件 → 该书必须不存在。这条断言证明 4a 的通过不是碰巧。
"$BIN" dump --library-dir "$TMP/wal/main-only" > "$TMP/main-dump.json"
python3 -c "
import json
d = json.load(open('$TMP/main-dump.json'))
ids = {b['assetId'] for b in d['books']}
assert 'book-in-wal' not in ids, '只复制主库竟然也读到了 WAL 数据——说明 4a 的测试无效'
" || fail "主库单独读取的对照断言失败"
pass "对照组：只复制主库确实会丢数据（证明 WAL 复制是必要的）"

echo ""
echo "全部冒烟测试通过。"
