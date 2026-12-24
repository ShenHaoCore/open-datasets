"""从 datasets/countries 生成 countries 播种 SQL。

用法::

    python schema/countries/build/generate_seed.py
    python schema/countries/build/generate_seed.py --check

约定：MSSQL 产物 UTF-8 BOM + CRLF，并打开过滤索引需要的 SET 选项；
PostgreSQL 产物无 BOM + LF；iso3 / ccn3 空值输出 NULL。
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import tempfile
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
SCHEMA_DIR = HERE.parent
REPO = SCHEMA_DIR.parent.parent
SOURCE_JSON = REPO / "datasets" / "countries" / "countries.json"

BATCH = 100
BOM = b"\xef\xbb\xbf"
PG_EOL = "\n"
MSSQL_EOL = "\r\n"

COLS = [
    "iso2",
    "iso3",
    "ccn3",
    "name_zh",
    "name_en",
    "name_en_official",
    "capital",
    "region",
    "subregion",
    "dial_code",
    "phone_prefix",
    "lat",
    "lng",
    "area",
    "flag_file",
]

STR_MAX = {
    "name_zh": 64,
    "name_en": 128,
    "name_en_official": 128,
    "capital": 64,
    "region": 32,
    "subregion": 64,
    "dial_code": 8,
    "phone_prefix": 8,
    "flag_file": 32,
}


def esc(value: str) -> str:
    return value.replace("'", "''")


def load_rows() -> list[dict]:
    raw = json.loads(SOURCE_JSON.read_text(encoding="utf-8"))
    rows: list[dict] = []
    for r in raw:
        area = r.get("area")
        if area is not None and area < 0:
            area = None
        rows.append(
            {
                "iso2": (r.get("iso2") or "").strip(),
                "iso3": (r.get("iso3") or "").strip() or None,
                "ccn3": (r.get("ccn3") or "").strip() or None,
                "name_zh": r.get("name_zh") or "",
                "name_en": r.get("name_en") or "",
                "name_en_official": r.get("name_en_official") or "",
                "capital": r.get("capital") or "",
                "region": r.get("region") or "",
                "subregion": r.get("subregion") or "",
                "dial_code": r.get("dial_code") or "",
                "phone_prefix": r.get("phone_prefix") or "",
                "lat": r.get("lat"),
                "lng": r.get("lng"),
                "area": area,
                "flag_file": r.get("flag_file") or "",
            }
        )
    rows.sort(key=lambda r: r["iso2"])
    return rows


def validate(rows: list[dict]) -> None:
    if not rows:
        raise SystemExit("countries 数据为空")
    for col in ("iso2",):
        dup = [k for k, v in Counter(r[col] for r in rows).items() if v > 1]
        if dup:
            raise SystemExit(f"{col} 重复：{dup[:5]}")
    for col in ("iso3", "ccn3"):
        dup = [k for k, v in Counter(r[col] for r in rows if r[col]).items() if v > 1]
        if dup:
            raise SystemExit(f"{col} 重复：{dup[:5]}")

    for r in rows:
        iso2 = r["iso2"]
        if not re.fullmatch(r"[A-Z]{2}", iso2):
            raise SystemExit(f"iso2 非法：{iso2!r}")
        if r["iso3"] is not None and not re.fullmatch(r"[A-Z]{3}", r["iso3"]):
            raise SystemExit(f"iso3 非法：{iso2} {r['iso3']!r}")
        if r["ccn3"] is not None and not re.fullmatch(r"[0-9]{3}", r["ccn3"]):
            raise SystemExit(f"ccn3 非法：{iso2} {r['ccn3']!r}")
        for col in ("name_zh", "name_en", "dial_code", "phone_prefix", "flag_file"):
            if not r[col]:
                raise SystemExit(f"必填字段为空：{iso2} {col}")
        if not r["phone_prefix"].startswith("+"):
            raise SystemExit(f"phone_prefix 必须以 + 开头：{iso2} {r['phone_prefix']!r}")
        for col, max_len in STR_MAX.items():
            if len(r[col]) > max_len:
                raise SystemExit(f"字段超长：{iso2} {col}={len(r[col])}>{max_len}")
        if r["lat"] is not None and not -90 <= r["lat"] <= 90:
            raise SystemExit(f"lat 越界：{iso2} {r['lat']}")
        if r["lng"] is not None and not -180 <= r["lng"] <= 180:
            raise SystemExit(f"lng 越界：{iso2} {r['lng']}")
        if r["area"] is not None and r["area"] < 0:
            raise SystemExit(f"area 为负：{iso2} {r['area']}")


def sql_literal(row: dict, col: str, dialect: str) -> str:
    val = row[col]
    if val is None:
        return "NULL"
    if col in ("lat", "lng", "area"):
        return str(val)
    if dialect == "mssql":
        return "N'" + esc(str(val)) + "'"
    return "'" + esc(str(val)) + "'"


def render_insert_batch(rows: list[dict], dialect: str, eol: str) -> str:
    table = "dbo.countries" if dialect == "mssql" else "countries"
    col_list = ", ".join(COLS)
    value_lines = [
        "(" + ", ".join(sql_literal(r, c, dialect) for c in COLS) + ")" for r in rows
    ]
    body = ("," + eol).join(value_lines)
    return f"INSERT INTO {table} ({col_list}) VALUES{eol}{body};"


def render_batches(rows: list[dict], dialect: str, eol: str) -> list[str]:
    parts = []
    for i in range(0, len(rows), BATCH):
        parts.append(render_insert_batch(rows[i : i + BATCH], dialect, eol))
        parts.append("")
    return parts


def render_pg_up(rows: list[dict]) -> str:
    parts = [
        f"-- countries 播种：{len(rows)} 条（由 build/generate_seed.py 生成，勿手改）",
        "-- 来源：datasets/countries/countries.json",
        "-- 本文件为 UTF-8 无 BOM + LF；MSSQL 侧刻意不同，勿互相复制",
        "",
        "BEGIN;",
        "",
        "DELETE FROM countries;",
        "",
    ]
    parts.extend(render_batches(rows, "pg", PG_EOL))
    parts.append("COMMIT;")
    parts.append("")
    parts.append("ANALYZE countries;")
    return PG_EOL.join(parts) + PG_EOL


def render_pg_down() -> str:
    return PG_EOL.join(
        [
            "-- 回滚本批播种数据（PostgreSQL）",
            "DELETE FROM countries;",
            "",
        ]
    )


def render_mssql_up(rows: list[dict]) -> str:
    parts = [
        f"-- countries 播种：{len(rows)} 条（由 build/generate_seed.py 生成，勿手改）",
        "-- 来源：datasets/countries/countries.json",
        "-- 本文件必须为 UTF-8 with BOM：sqlcmd 按系统 ACP 解码，缺 BOM 会静默丢弃整批",
        "",
        "-- 表带过滤唯一索引，DML 要求 QUOTED_IDENTIFIER / ANSI_NULLS 等为 ON（sqlcmd 默认 OFF）",
        "SET QUOTED_IDENTIFIER ON;",
        "SET ANSI_NULLS ON;",
        "SET ANSI_PADDING ON;",
        "SET ANSI_WARNINGS ON;",
        "SET ARITHABORT ON;",
        "SET CONCAT_NULL_YIELDS_NULL ON;",
        "SET NUMERIC_ROUNDABORT OFF;",
        "GO",
        "",
        "SET NOCOUNT ON;",
        "SET XACT_ABORT ON;",
        "BEGIN TRANSACTION;",
        "",
        "DELETE FROM dbo.countries;",
        "",
    ]
    parts.extend(render_batches(rows, "mssql", MSSQL_EOL))
    parts.append("COMMIT TRANSACTION;")
    parts.append("GO")
    parts.append("")
    parts.append("UPDATE STATISTICS dbo.countries WITH FULLSCAN;")
    parts.append("GO")
    return MSSQL_EOL.join(parts) + MSSQL_EOL


def render_mssql_down() -> str:
    return MSSQL_EOL.join(
        [
            "-- 回滚本批播种数据（SQL Server）",
            "-- 表带过滤唯一索引，DML 要求 7 个 SET 选项（sqlcmd 默认 OFF）",
            "SET QUOTED_IDENTIFIER ON;",
            "SET ANSI_NULLS ON;",
            "SET ANSI_PADDING ON;",
            "SET ANSI_WARNINGS ON;",
            "SET ARITHABORT ON;",
            "SET CONCAT_NULL_YIELDS_NULL ON;",
            "SET NUMERIC_ROUNDABORT OFF;",
            "GO",
            "",
            "DELETE FROM dbo.countries;",
            "GO",
            "",
        ]
    )


def render_all(rows: list[dict]) -> dict[str, bytes]:
    return {
        "postgresql/002_seed_countries.up.sql": render_pg_up(rows).encode("utf-8"),
        "postgresql/002_seed_countries.down.sql": render_pg_down().encode("utf-8"),
        "mssql/002_seed_countries.up.sql": BOM + render_mssql_up(rows).encode("utf-8"),
        "mssql/002_seed_countries.down.sql": BOM + render_mssql_down().encode("utf-8"),
    }


def generate(rows: list[dict], out_dir: Path) -> None:
    for rel, data in render_all(rows).items():
        path = out_dir / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)


def check(rows: list[dict]) -> int:
    with tempfile.TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        generate(rows, tmp_dir)
        diffs = []
        for rel in render_all(rows):
            a, b = SCHEMA_DIR / rel, tmp_dir / rel
            if not a.exists():
                diffs.append(f"{rel}: 现有文件缺失")
            elif a.read_bytes() != b.read_bytes():
                diffs.append(f"{rel}: 字节不一致")
        if diffs:
            print(f"[check] 发现 {len(diffs)} 处差异：")
            for d in diffs:
                print("   ", d)
            return 1
        print("[check] 全部一致：4 个播种文件")
        return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--check", action="store_true", help="只校验现有文件能否被复现，不写回")
    args = parser.parse_args()

    if not SOURCE_JSON.exists():
        raise SystemExit(f"缺少数据文件：{SOURCE_JSON}")

    rows = load_rows()
    validate(rows)

    if args.check:
        return check(rows)

    generate(rows, SCHEMA_DIR)
    ids = sum(1 for r in rows if r["iso3"])
    print(f"[seed] 写入 {len(rows)} 行（iso3 {ids}）")
    print("[seed] postgresql/002_seed_countries.*.sql（LF，无 BOM）")
    print("[seed] mssql/002_seed_countries.*.sql（CRLF，UTF-8 with BOM）")
    return 0


if __name__ == "__main__":
    sys.exit(main())