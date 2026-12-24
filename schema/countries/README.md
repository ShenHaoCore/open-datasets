# countries

国家/地区主数据的数据库迁移（MSSQL / PostgreSQL）。

**这是应用侧 schema，数据源是 [`datasets/countries`](../../datasets/countries/)。** 表里只落
扁平主字段，给 `geo_division` 提供可 JOIN 的国家名/区号/坐标；嵌套字段（货币、语言、邻国、
TLD 等）不拆子表，继续留在数据集 JSON 里。

## 文件

| 文件 | 说明 |
|---|---|
| `postgresql/001_create_countries.up.sql` | PostgreSQL 建表（13+） |
| `postgresql/001_create_countries.down.sql` | PostgreSQL 回滚建表 |
| `postgresql/002_seed_countries.up.sql` | PostgreSQL 播种全部 244 条 |
| `postgresql/002_seed_countries.down.sql` | PostgreSQL 回滚播种 |
| `mssql/001_create_countries.up.sql` | SQL Server 建表（2016+） |
| `mssql/001_create_countries.down.sql` | SQL Server 回滚建表 |
| `mssql/002_seed_countries.up.sql` | SQL Server 播种全部 244 条 |
| `mssql/002_seed_countries.down.sql` | SQL Server 回滚播种 |
| `build/generate_seed.py` | 从 `datasets/countries/countries.json` 重新生成播种 SQL（带 `--check`） |

## 应用

```bash
# PostgreSQL
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f schema/countries/postgresql/001_create_countries.up.sql
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f schema/countries/postgresql/002_seed_countries.up.sql

# SQL Server（sqlcmd）
sqlcmd -S localhost -d your_db -E -b -i schema/countries/mssql/001_create_countries.up.sql
sqlcmd -S localhost -d your_db -E -b -i schema/countries/mssql/002_seed_countries.up.sql
```

播种是**幂等**的：`DELETE FROM countries` 后整批重插 244 条（本表就是 `datasets/countries`
全量，不做增量合并）。主键是自然键 `iso2`，重播种不会产生代理键漂移。播种结束会自动刷新
统计信息（PostgreSQL 执行 `ANALYZE countries;`，SQL Server 执行
`UPDATE STATISTICS dbo.countries WITH FULLSCAN;`）。

重新生成并校验播种文件（改动了源数据或生成脚本后执行）：

```bash
python schema/countries/build/generate_seed.py
python schema/countries/build/generate_seed.py --check
```

### SQL Server 侧两个必读的坑（与 `geo_division` 同源）

1. **脚本必须带 UTF-8 BOM。** ODBC 版 `sqlcmd -i` 按系统 ACP 解码输入文件，不带 BOM 的
   中文会被静默丢弃 —— exit 0、无消息、零落库。`.gitattributes` 已为
   `schema/*/mssql/*.sql` 指定 CRLF；BOM 属于文件内容，不会被归一化。
2. **表上有过滤索引，建索引与 DML 要求 7 个 SET 选项。** `UQ_countries_iso3` /
   `UQ_countries_ccn3` 是带 `WHERE ... IS NOT NULL` 的过滤唯一索引，要求
   `QUOTED_IDENTIFIER ON`、`ANSI_NULLS ON`、`ANSI_PADDING ON`、`ANSI_WARNINGS ON`、
   `ARITHABORT ON`、`CONCAT_NULL_YIELDS_NULL ON`、`NUMERIC_ROUNDABORT OFF`。DDL 与播种
   脚本首部已全部显式打开；**用 sqlcmd 手工做 DML 要加 `-I`**（SSMS / ADO.NET 默认满足）。

## 字段

| 字段 | 类型 | 可空 | 说明 |
|---|---|---|---|
| `iso2` | `CHAR(2)` | 否 | ISO 3166-1 alpha-2，大写两字母，**主键** |
| `iso3` | `CHAR(3)` | 是 | ISO 3166-1 alpha-3；无则 `NULL`，非空全局唯一 |
| `ccn3` | `CHAR(3)` | 是 | ISO 3166-1 数字码（3 位）；无则 `NULL`，非空全局唯一 |
| `name_zh` | `VARCHAR(64)` | 否 | 中文常用名，如 `中国`、`中国香港` |
| `name_en` | `VARCHAR(128)` | 否 | 英文常用名，如 `China` |
| `name_en_official` | `VARCHAR(128)` | 否 | 英文官方全称；无则为空串 |
| `capital` | `VARCHAR(64)` | 否 | 首都；无或不确定为空串 |
| `region` | `VARCHAR(32)` | 否 | 洲/大区，如 `Asia`、`Europe`；无则为空串 |
| `subregion` | `VARCHAR(64)` | 否 | 次区域，如 `Eastern Asia`；无则为空串 |
| `dial_code` | `VARCHAR(8)` | 否 | 国际电话区号（不含 `+`），如 `86` |
| `phone_prefix` | `VARCHAR(8)` | 否 | 国际电话前缀（含 `+`），如 `+86` |
| `lat` | `NUMERIC(9,6)` | 是 | 纬度（-90～90）；无则 `NULL` |
| `lng` | `NUMERIC(9,6)` | 是 | 经度（-180～180）；无则 `NULL` |
| `area` | `NUMERIC(14,2)` | 是 | 面积（平方公里）；无则 `NULL` |
| `flag_file` | `VARCHAR(32)` | 否 | 本地国旗 SVG 相对路径，如 `flags/cn.svg` |
| `updated_at` | 时间戳 | 否 | 行更新时间，默认当前时间 |

MSSQL 的字符字段对应 `NVARCHAR`；`updated_at` 为 `DATETIMEOFFSET`。类型名与字段口径由
建表脚本末尾的 `COMMENT ON` / `sp_addextendedproperty` 固化。

## 约束与索引

| 对象 | 作用 |
|---|---|
| `PK (iso2)` | 国家/地区唯一标识；不另设自增 `id` |
| `UQ (iso3) WHERE iso3 IS NOT NULL` | alpha-3 非空时全局唯一 |
| `UQ (ccn3) WHERE ccn3 IS NOT NULL` | 数字码非空时全局唯一 |
| `CK` × 10 | `iso2`/`iso3`/`ccn3` 格式、`name_zh`/`name_en` 非空、`dial_code` 非空、`phone_prefix` 以 `+` 开头、`lat`/`lng` 范围、`area >= 0` |

## 设计取舍

① **只落扁平核心字段，不建货币/语言/邻国子表。** `currencies`、`languages`、`borders`、
`tld`、`area_codes` 是嵌套结构或低频展示数据，本仓库没有查询它们的数据库需求；连同
`independent` / `un_member` / `landlocked` / `status` / `priority` / `flag_emoji` /
`has_flag` 等辅助字段一并留在 `datasets/countries`。真需要时再加列或建子表，避免现在
为假想需求做 EAV 或多对多。

② **用 `iso2` 做主键，不设代理 `id`。** `iso2` 来自 ISO 标准且全量唯一（244/244），
区划表 `geo_division.country` 也只存这两字母；加自增 `id` 只会多一层映射。

③ **`iso3` / `ccn3` 可空 + 部分唯一索引，不拿 `''` 占位。** 数据里 `AC` 无 `iso3`，
`AC` / `XK` 无 `ccn3`；用 `NULL` 表达“标准里没有这个码”，唯一索引只约束非空值，
不会把多个无码地区判成重复。

④ **不与 `geo_division` 互建外键。** 查询按 `geo_division.country = countries.iso2`
逻辑关联；国家数据集更新（新增/调整地区条目）不应被区划表写入顺序绑死，两边保持
独立可重播种。

⑤ **入库时只做两处空值归一。** 源数据用空串表示缺失的 `iso3` / `ccn3` 转成 `NULL`；
`SJ`（斯瓦尔巴和扬马廷）的 `area = -1` 是上游占位值，入库转成 `NULL`，不把哨兵值
当真实面积。其余文本字段保持空串，与 `geo_division` 的“无名则空串”一致。

## 校验

```bash
python schema/countries/build/generate_seed.py --check  # 4 个播种文件逐字节一致
```

## 许可

- 表结构 SQL、生成脚本与文档：MIT（同仓库根 `LICENSE`）。
- 数据字段来自 [`datasets/countries`](../../datasets/countries/)，其许可与署名见该目录
  `README.md`（ODbL-1.0 等）。