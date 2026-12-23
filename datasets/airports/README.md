# airports

全球**有 IATA 三字码**的大 / 中 / 小型机场清单：IATA、ICAO、英文名、国家、行政区、
城市、坐标、海拔、类型、是否定期航班。

数据来自 [OurAirports](https://ourairports.com/data/) 公开 CSV（公有领域 / Unlicense），
快照锁定在 `build/airports.source.csv`。记录按 `iata` 升序。

## 文件清单

| 文件 | 说明 |
|---|---|
| `airports.json` | 主数据，UTF-8（无 BOM），CRLF，**每条记录一行** |
| `airports.csv` | 同上的表格版，UTF-8 **含 BOM** |
| `airports.js` | `window.AIRPORTS = [...]`，浏览器 `<script src>` 直接引 |
| `build/` | 上游快照、生成脚本、回归校验 |

## 字段字典

| 字段 | 类型 | 说明 |
|---|---|---|
| `iata` | string | IATA 三字码，大写；**本数据集内唯一** |
| `icao` | string | ICAO 四字码；无则为空串 |
| `ident` | string | OurAirports 文本标识（优先 ICAO，否则本地/内部码） |
| `name_en` | string | 英文名（上游 `name`） |
| `name_zh` | string | 中文名；有则填，无则空串（覆盖约一半，见下） |
| `country` | string | ISO 3166-1 alpha-2，大写 |
| `region` | string | ISO 3166-2 风格行政区码，如 `CN-BJ`、`US-CA` |
| `city` | string | 所属城市 / municipality；无则为空串 |
| `lat` / `lng` | number | 纬度 / 经度（度） |
| `elevation_ft` | number \| null | 海拔（英尺）；无则为 `null` |
| `type` | string | `large_airport` / `medium_airport` / `small_airport` |
| `scheduled` | boolean | 是否有定期客运航班（上游 `scheduled_service`） |

## 收录口径

只保留同时满足：

1. `type` 为大型 / 中型 / 小型机场（不含 heliport、closed、水上机场等）
2. 有非空 IATA

当前 **8798** 条（1172 大型 · 3396 中型 · 4230 小型；其中定期航班 4008）。
全量 OurAirports 另有八万余条（含停用、直升机场等），不在本集。

## 容易踩的语义

1. **主键用 `iata`。** 业务侧选机场一般看三字码；`ident` 留给对齐 OurAirports。
2. **`icao` 可空。** 少数有 IATA 的机场没有 ICAO。
3. **`name_zh` 不完整。** 约 **4690 / 8798** 有中文（中国大陆约 292 / 318）。
   来源：Wikidata 中文标签 + 少量人工覆盖；常见繁体字已转简体。无中文时用 `name_en`。
4. **`scheduled=false` 仍可能有 IATA**（货运、季节性、已弱化客运等），不要等同于「无此机场」。
5. **坐标是机场参考点**，不是航站楼精确位置。

## 数据来源

| 来源 | 版本 | 用途 |
|---|---|---|
| [OurAirports airports.csv](https://davidmegginson.github.io/ourairports-data/airports.csv) | 快照见 `build/airports.source.csv` | 机场主数据 |
| [Wikidata](https://www.wikidata.org/) P238 + `rdfs:label@zh` | 快照见 `build/name_zh.source.json` | 中文名 |
| `build/name_zh.overrides.json` | — | 人工校对中文名（优先） |

编辑决策（类型过滤、只要 IATA、中文合并）在 `build/generate.py`。

## 重建

依赖：Python ≥3.10。

```bash
cd datasets/airports
./build/build.sh
./build/build.sh --check
```

Windows：

```bash
cd datasets/airports/build
python generate.py
python generate.py --check
```

更新上游快照（会改变产物，需重新 `--check` / 提交）：

```bash
# 覆盖 build/airports.source.csv 后重跑 generate.py
curl -L -o build/airports.source.csv \
  https://davidmegginson.github.io/ourairports-data/airports.csv
```

## 用法

```js
const byIata = Object.fromEntries(AIRPORTS.map(a => [a.iata, a]));
byIata.PEK; // 北京首都
AIRPORTS.filter(a => a.country === 'CN' && a.type === 'large_airport');
```

```python
import json
rows = json.load(open("airports.json", encoding="utf-8"))
pek = next(r for r in rows if r["iata"] == "PEK")
```

## 已知缺口

- **中文名未全覆盖**（约 53%）；小机场 / 无 Wikidata 中文标签者为空。
- **无航司 / 航线 / 航站楼。**
- **无跑道明细**（OurAirports 另有 `runways.csv`，本版未收）。

## 许可与署名

- 上游 OurAirports 数据：**公有领域**（[Unlicense](https://github.com/davidmegginson/ourairports-data) / 站点说明可自由使用；建议署名）。
- Wikidata 标签：CC0；人工覆盖与脚本：MIT。
- 本目录生成脚本与文档：MIT。
