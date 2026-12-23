# -*- coding: utf-8 -*-
"""生成 airports 数据集（全球有 IATA 码的大/中/小型机场）。

输入：
- build/airports.source.csv（OurAirports 快照，入库锁定）
- build/name_zh.source.json（Wikidata 中文标签快照）
- build/name_zh.overrides.json（人工校对，优先）

输出：airports.json / airports.csv / airports.js

口径：
- 仅 type ∈ large_airport / medium_airport / small_airport
- 必须有 IATA（三字码）；本过滤下 IATA 全局唯一
- 不含 heliport / closed / seaplane_base 等
- name_zh：overrides > Wikidata；无则空串；繁体机场常用字转简体

用法::

    python build/generate.py [--out DIR] [--check]
"""

from __future__ import annotations

import argparse
import csv
import io
import json
import sys
import tempfile
from collections import Counter
from pathlib import Path

HERE = Path(__file__).resolve().parent
DATASET_DIR = HERE.parent
SOURCE = HERE / "airports.source.csv"
NAME_ZH_SOURCE = HERE / "name_zh.source.json"
NAME_ZH_OVERRIDES = HERE / "name_zh.overrides.json"

JSON_NAME = "airports.json"
CSV_NAME = "airports.csv"
JS_NAME = "airports.js"

KEEP_TYPES = frozenset({"large_airport", "medium_airport", "small_airport"})

# shortcut: 仅单字繁→简；完整 OpenCC 另议。多字专名放 name_zh.overrides.json
TRAD_TO_SIMP = str.maketrans(
    "機場國際東灣縣華門臺濟漢廣廈長貴慶雲陝寧遼龍鳳齊舊磯約傑迺蘭魯亞爾奧達紐羅",
    "机场国际东湾县华门台济汉广厦长贵庆云陕宁辽龙凤齐旧矶约杰乃兰鲁亚尔奥达纽罗",
)

CSV_HEADER = [
    "IATA",
    "ICAO",
    "Ident",
    "Name",
    "名称(中文)",
    "国家",
    "行政区",
    "城市",
    "纬度",
    "经度",
    "海拔(英尺)",
    "类型",
    "定期航班",
]


def parse_float(value: str):
    value = (value or "").strip()
    if not value:
        return None
    return float(value)


def parse_int(value: str):
    value = (value or "").strip()
    if not value:
        return None
    return int(float(value))


def to_simplified(text: str) -> str:
    return text.translate(TRAD_TO_SIMP)


def load_name_zh() -> dict[str, str]:
    """overrides 覆盖 Wikidata；值做常见繁→简。"""
    names: dict[str, str] = {}
    if NAME_ZH_SOURCE.exists():
        raw = json.loads(NAME_ZH_SOURCE.read_text(encoding="utf-8"))
        for k, v in (raw.get("names") or {}).items():
            key = str(k).strip().upper()
            val = to_simplified(str(v).strip())
            if len(key) == 3 and key.isalpha() and val:
                names[key] = val
    if NAME_ZH_OVERRIDES.exists():
        raw = json.loads(NAME_ZH_OVERRIDES.read_text(encoding="utf-8"))
        for k, v in (raw.get("names") or {}).items():
            key = str(k).strip().upper()
            val = to_simplified(str(v).strip())
            if len(key) == 3 and key.isalpha() and val:
                names[key] = val
    return names


def load_rows(path: Path) -> list[dict]:
    if not path.exists():
        raise SystemExit(f"缺少上游快照: {path}")

    name_zh_map = load_name_zh()
    out: list[dict] = []
    with path.open(encoding="utf-8", newline="") as f:
        for r in csv.DictReader(f):
            iata = (r.get("iata_code") or "").strip().upper()
            typ = (r.get("type") or "").strip()
            if not iata or typ not in KEEP_TYPES:
                continue
            if len(iata) != 3 or not iata.isalpha():
                raise SystemExit(f"异常 IATA: {iata!r} ident={r.get('ident')}")

            country = (r.get("iso_country") or "").strip().upper()
            if len(country) != 2:
                raise SystemExit(f"异常国家码: {country!r} iata={iata}")

            out.append(
                {
                    "iata": iata,
                    "icao": (r.get("icao_code") or "").strip().upper(),
                    "ident": (r.get("ident") or "").strip(),
                    "name_en": (r.get("name") or "").strip(),
                    "name_zh": name_zh_map.get(iata, ""),
                    "country": country,
                    "region": (r.get("iso_region") or "").strip(),
                    "city": (r.get("municipality") or "").strip(),
                    "lat": parse_float(r.get("latitude_deg") or ""),
                    "lng": parse_float(r.get("longitude_deg") or ""),
                    "elevation_ft": parse_int(r.get("elevation_ft") or ""),
                    "type": typ,
                    "scheduled": (r.get("scheduled_service") or "").strip().lower() == "yes",
                }
            )

    out.sort(key=lambda r: (r["iata"], r["ident"]))
    return out


def validate(rows: list[dict]) -> None:
    if len(rows) < 8000:
        raise SystemExit(f"条数异常偏少: {len(rows)}")

    iata_dup = [k for k, v in Counter(r["iata"] for r in rows).items() if v > 1]
    if iata_dup:
        raise SystemExit(f"IATA 重复: {iata_dup[:10]}")

    ident_dup = [k for k, v in Counter(r["ident"] for r in rows).items() if v > 1]
    if ident_dup:
        raise SystemExit(f"ident 重复: {ident_dup[:10]}")

    for r in rows:
        if not r["name_en"]:
            raise SystemExit(f"名称为空: {r['iata']}")
        if r["lat"] is None or r["lng"] is None:
            raise SystemExit(f"缺坐标: {r['iata']}")
        if r["type"] not in KEEP_TYPES:
            raise SystemExit(f"类型非法: {r['iata']} {r['type']}")


def write_text(path: Path, text: str) -> None:
    path.write_text(text, encoding="utf-8", newline="")


def write_json(path: Path, records: list[dict]) -> None:
    lines = [json.dumps(r, ensure_ascii=False, separators=(",", ":")) for r in records]
    body = "[\r\n" + ",\r\n".join(lines) + "\r\n]"
    write_text(path, body)


def write_js(path: Path, records: list[dict]) -> None:
    write_text(path, "window.AIRPORTS = " + json.dumps(records, ensure_ascii=False) + ";\r\n")


def write_csv(path: Path, records: list[dict]) -> None:
    buf = io.StringIO(newline="")
    writer = csv.writer(buf, lineterminator="\r\n")
    writer.writerow(CSV_HEADER)
    for r in records:
        writer.writerow(
            [
                r["iata"],
                r["icao"],
                r["ident"],
                r["name_en"],
                r["name_zh"],
                r["country"],
                r["region"],
                r["city"],
                "" if r["lat"] is None else r["lat"],
                "" if r["lng"] is None else r["lng"],
                "" if r["elevation_ft"] is None else r["elevation_ft"],
                r["type"],
                "yes" if r["scheduled"] else "no",
            ]
        )
    path.write_bytes(b"\xef\xbb\xbf" + buf.getvalue().encode("utf-8"))


def generate(out_dir: Path) -> list[dict]:
    records = load_rows(SOURCE)
    validate(records)
    out_dir.mkdir(parents=True, exist_ok=True)
    write_json(out_dir / JSON_NAME, records)
    write_csv(out_dir / CSV_NAME, records)
    write_js(out_dir / JS_NAME, records)

    types = Counter(r["type"] for r in records)
    sched = sum(1 for r in records if r["scheduled"])
    zh_n = sum(1 for r in records if r["name_zh"])
    print(f"[generate] {JSON_NAME} / {CSV_NAME} / {JS_NAME} → {out_dir}")
    print(f"[generate] 记录 {len(records)} 条 · 定期航班 {sched} · 中文名 {zh_n}")
    print(
        "[generate] 类型 · "
        + " · ".join(f"{k} {v}" for k, v in sorted(types.items()))
    )
    return records


def check(out_dir: Path) -> int:
    with tempfile.TemporaryDirectory() as tmp:
        tmp_dir = Path(tmp)
        generate(tmp_dir)
        diffs = []
        for name in (JSON_NAME, CSV_NAME, JS_NAME):
            a, b = out_dir / name, tmp_dir / name
            if not a.exists():
                diffs.append(f"{name}: 现有文件缺失")
            elif a.read_bytes() != b.read_bytes():
                diffs.append(f"{name}: 字节不一致")
        if diffs:
            print(f"[check] 发现 {len(diffs)} 处差异：")
            for d in diffs:
                print("   ", d)
            return 1
        print(f"[check] 全部一致：{JSON_NAME} / {CSV_NAME} / {JS_NAME}")
        return 0


def main() -> int:
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--out", type=Path, default=DATASET_DIR, help="输出目录")
    parser.add_argument("--check", action="store_true", help="只校验，不写回")
    args = parser.parse_args()

    if args.check:
        return check(args.out)
    generate(args.out)
    return 0


if __name__ == "__main__":
    sys.exit(main())
