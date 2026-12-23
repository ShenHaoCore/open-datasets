# identity_document

居民身份证的数据库迁移（MSSQL / PostgreSQL）。

> **这是应用侧 schema，不是数据集。** 本目录只有 DDL，不含任何数据；真实证件信息
> （哪怕是脱敏样例）都不要提交到本仓库。

## 为什么是两张表

| 表 | 职责 |
|---|---|
| `identity_document` | 居民身份证事实：一人一行，号码（明文）、姓名、有效期、状态 |
| `identity_document_access_log` | 访问审计：谁、何时、为什么看了它（只追加） |

**范围只限居民身份证，一人一张、一人一行**：不建 `doc_type`、`subject_id`、
`superseded_by`，也不存护照/居住证等其他证件。换证直接更新 `valid_from` /
`valid_to` / `issuing_authority`，号码 `doc_no` 保持不可改；吊销/失效改 `status`。

**和 `schema/person` 的关系：两套并列的 schema，不合并、不建外键，也不在本表存 person
主键。** `person` 存的是"这个人叫什么、怎么联系、多高多重"（可脱敏、可公开样例）；
`identity_document` 存的是"凭什么证明他是他"。两者的合规等级差一个量级，放在同一
schema 里会让"能读 person 的人"顺手能 join 到证件表——**物理分开是防线，不是洁癖**。
需要跨两者查询时，在应用层维护映射（例如业务侧的 person ↔ 证件映射表），库层不给捷径。

## 号码怎么存（明文口径）

**证件号码直接存 `doc_no` 明文**，不保留 hash / 密文 / 掩码列。写入前由应用完成规范化：

1. 去掉首尾空白、全角转半角；
2. 15 位老号升为 18 位（同一人不能两条记录）；
3. 末位 `x` 转大写 `X`；
4. 数据库兜底：`doc_no` 长度固定 18、`CHECK` 强制前 17 位数字 + 末位数字或 `X`；
   `doc_no` 全局唯一。MSSQL 的 `doc_no` 用 `Latin1_General_BIN2`，小写 `x` 会被 CHECK 拒绝。

明文存储意味着数据库侧不再有"不可逆"保护，下面几条由部署与应用承担：

- **列权限最小化**：普通业务账号不直接授予 `doc_no` 的 `SELECT`，需要展示时走只返回
  末 4 位的视图/存储过程或专用角色；审计查询单独授权。
- **展示脱敏在应用层**：列表与导出默认只显示后 4 位（如 `**************1234`），
  明文仅在单条审批场景返回。
- **存储与备份加密**：磁盘/TDE、备份介质、只读副本与 CDC/日志同等敏感。
- **查询日志**：不要把号码拼进 SQL 文本；使用参数化查询，避免慢日志、执行计划、
  错误消息里落明文。

## 文件

| 文件 | 说明 |
|---|---|
| `postgresql/001_create_identity_document.up.sql` | PostgreSQL 建表（13+） |
| `postgresql/001_create_identity_document.down.sql` | PostgreSQL 回滚 |
| `mssql/001_create_identity_document.up.sql` | SQL Server 建表（2016+） |
| `mssql/001_create_identity_document.down.sql` | SQL Server 回滚 |

## 应用

```bash
# PostgreSQL
psql "$DATABASE_URL" -v ON_ERROR_STOP=1 -f schema/identity_document/postgresql/001_create_identity_document.up.sql

# SQL Server（sqlcmd）
sqlcmd -S localhost -d your_db -E -b -i schema/identity_document/mssql/001_create_identity_document.up.sql
```

脚本是**幂等**的：表/索引/触发器/扩展属性都带存在性判断，重复执行不会报错也不会改数据。

### SQL Server 侧两个必读的坑（与 `geo_division` 同源）

1. **脚本必须带 UTF-8 BOM。** ODBC 版 `sqlcmd -i` 按系统 ACP 解码输入文件，不带 BOM
   的中文会被静默丢弃 —— exit 0、无消息、零落库。`.gitattributes` 已为
   `schema/*/mssql/*.sql` 指定 CRLF，BOM 属于文件内容，不会被归一化。
2. **表上有过滤索引，建索引与 DML 要求 7 个 SET 选项。** 除了 `QUOTED_IDENTIFIER ON`
   和 `ANSI_NULLS ON`，还需要 `ANSI_PADDING ON`、`ANSI_WARNINGS ON`、`ARITHABORT ON`、
   `CONCAT_NULL_YIELDS_NULL ON`、`NUMERIC_ROUNDABORT OFF`。迁移脚本首部已全部显式打开；
   **用 sqlcmd 手工做 DML 要加 `-I`**（SSMS / ADO.NET 默认满足）。

## 字段

### identity_document

| 字段 | 类型 | 可空 | 说明 |
|---|---|---|---|
| `id` | `UUID` / `UNIQUEIDENTIFIER` | 否 | 行标识，默认生成；供审计表逻辑引用，不用号码做主键 |
| `doc_no` | `VARCHAR(18)` / `NVARCHAR(18)` | 否 | 规范化 18 位身份证号码明文；全局唯一，**写入后不可改** |
| `holder_name` | `VARCHAR(64)` | 否 | 姓名（明文） |
| `gender` | `CHAR(1)` | 否 | `M` / `F`，与号码第 17 位一致 |
| `birth_date` | `DATE` | 否 | 出生日期，与号码第 7-14 位一致 |
| `birth_place_code` | `CHAR(6)` | 否 | 籍贯区划码（号码前 6 位，GB/T 2260）；**不建外键**（见取舍 ②） |
| `issuing_authority` | `VARCHAR(128)` | 否 | 签发机关；换证时更新 |
| `valid_from` / `valid_to` | `DATE` | 否 / 是 | 有效期；`valid_to IS NULL` 即长期有效；换证时更新 |
| `status` | `VARCHAR(16)` | 否 | `active` / `expired` / `revoked` |
| `verification_status` | `VARCHAR(16)` | 否 | `unverified` / `verified` / `failed`；为 `verified` 当且仅当 `verified_at` 非空 |
| `verified_at` | 时间戳 | 是 | 最近一次核验通过时间；未通过或失败时必须为 NULL |
| `created_at` / `updated_at` / `deleted_at` | 时间戳 | 否 / 否 / 是 | `updated_at` 由应用显式写，触发器不代改 |

### identity_document_access_log

`id`（自增）、`doc_id`（被访问证件的逻辑 UUID，**不建外键**，见取舍 ⑨）、`actor_id`、
`action`（`create`/`view`/`export`/`verify`/`update`/`delete`）、
`purpose`（访问目的，**NOT NULL 且非空**）、`request_id`、`created_at`。
**只追加**：PG 用 `BEFORE UPDATE OR DELETE` + `BEFORE TRUNCATE` 触发器、MSSQL 用
`INSTEAD OF UPDATE, DELETE` 触发器拒绝改写；MSSQL 的 `TRUNCATE` 不触发 DML 触发器，
靠不向应用账号授予 `ALTER` 权限兜底。

## 约束与索引

| 对象 | 作用 |
|---|---|
| `PK (id)` | 行身份与号码解耦 |
| `UQ (doc_no)` | 一人一行：身份证号码全局唯一 |
| `CK` × 9 | 号码 18 位格式、性别 `M`/`F`、籍贯码 6 位数字、有效期不倒挂、状态/核验枚举、`verified` 与 `verified_at` 联动、审计 `purpose` 非空、审计 `action` 枚举 |
| `IX (birth_place_code)` | 按籍贯聚合 |
| `IX (valid_to) WHERE active` | 到期提醒 |
| 触发器 `forbid_no_change` | 禁止 UPDATE `doc_no`（换证只改有效期与签发信息） |
| 触发器 `access_log_immutable` | 删除/修改审计行直接报错 |

## 设计取舍

① **只做居民身份证、一人一行，不预留其他证件。** 居民身份证号码 18 位且一人一号，
号码本身即可唯一标识人；不建 `doc_type`、`subject_id`、`superseded_by`。护照、居住证
的字段规则与身份证不同，将来真要存应另建表或做类型明细，而不是现在把语义不同的证件
塞进一张表、把身份证字段全部放宽为可空。换证直接更新有效期与签发机关，不保留旧证历史行。

② **`birth_place_code` 不建外键到 `geo_division`。** 号码前 6 位是**签发时**的区划码，
而区划会撤并：莱芜 `371200`（2019 并入济南）、巢湖 `341400`（2011 拆分）仍出现在大量
在用身份证上，`geo_division` 只收现行码。硬外键会把这些真实数据全部挡掉。查询用
`LEFT JOIN geo_division`，匹配不到是正常结果。

③ **号码明文存储，安全边界移到部署侧。** `doc_no` 直接可读可查，唯一约束与精确查找
都用它本身，不再需要 hash/密文/掩码列；代价是任何能读该列的账号、备份、查询日志都会
看到完整号码，且号码不可撤销。使用前提：列权限最小化、展示与导出由应用只给末 4 位、
存储/备份加密、参数化查询、访问审计开启。若后续要加密，可新增密文列并做一次回填，
不需要动主键与唯一约束。

④ **号码不可变，有效期可改。** `doc_no` 的 UPDATE 会被触发器拒绝（改号会让审计记录
指向另一张证件），只能作废后重录；换证修改 `valid_from` / `valid_to` /
`issuing_authority` / `updated_at` 即可。

⑤ **`doc_no` 全局唯一，不按状态放宽。** 一人一行，不为同一号码保留 `replaced` 历史行；
吊销或软删后同号也不能再插入，需要恢复走原行更新。物理清理（DELETE）后号码才会释放；
若需永久拉黑，另建只含 `doc_no` + 时间的最小表。

⑥ **主键用 UUID 而不是号码。** 号码可能更正（重号、录入错误），行身份应独立于号码。

⑦ **不存派生值。** 没有 `is_long_term`、`age`、`is_adult`；`gender`/`birth_date`/
`birth_place_code` 是号码的事实拆分（用于查询与索引），不是计算结果。

⑧ **随机 UUID 的代价。** MSSQL 上 `NEWID()` 做主键会产生页分裂，PG 侧索引也会偏碎。
百万行以内可接受；再往上建议改 `NEWSEQUENTIALID()`，或换 `BIGINT` 主键 + 号码唯一。

⑨ **审计表不建 `doc_id` 外键。** 审计日志的保留期长于证件行：按保留期限 `DELETE`
证件行时外键会直接挡住清理；去掉外键后审计保留 `doc_id`（UUID 不复用）与访问记录，
清理与审计互不阻塞。代价是审计里的 `doc_id` 可能指向已删除的行，这是有意的语义。
审计只追加由触发器强制；失败或被拒的访问若与业务同事务回滚不会留痕，要审计失败访问需
另起独立连接写入。

## 典型查询

```sql
-- 按号查（号码由应用规范化后作为参数传入，禁止拼进 SQL 文本）
SELECT id, doc_no, holder_name, status
FROM identity_document
WHERE doc_no = :doc_no AND deleted_at IS NULL;

-- 90 天内到期（长期证件不参与）
SELECT id, doc_no, valid_to
FROM identity_document
WHERE status = 'active' AND deleted_at IS NULL
  AND valid_to IS NOT NULL AND valid_to <= CURRENT_DATE + 90;

-- 按籍贯聚合：区划可能已撤并，匹配不到属正常
SELECT d.name_zh, COUNT(*) AS n
FROM identity_document i
LEFT JOIN geo_division d
       ON d.country = 'CN' AND d.code = i.birth_place_code
GROUP BY d.name_zh
ORDER BY n DESC;
```

## 合规清单

本表一旦落生产库，下面几条不是"建议"而是前提：

- **最小必要**：住址、民族、照片一律不建列。照片放对象存储，需要时加
  `portrait_object_key`，并单独授权。
- **列权限最小化**：`doc_no` 明文可读，普通业务账号不得直接 `SELECT`；展示走只返回
  末 4 位的视图/存储过程或专用角色，审计查询单独授权。
- **目的限定**：`purpose` 由 CHECK 强制非空；没有明确业务目的不得查询。
- **审计同事务**：`view`/`export` 的日志必须与业务操作同一事务提交，否则审计可被绕过；
  被拒绝的访问如需留痕，用独立事务或独立连接追记（同事务会随回滚消失）。
- **导出脱敏**：批量导出只给末 4 位；需要明文的场景单条、单独审批、单独留痕。
- **传输与存储**：应用到库的链路加密（TLS）、磁盘/TDE、备份介质与只读副本同等加密；
  查询使用参数化，避免日志/执行计划落明文。
- **保留期限**：到期或吊销后可物理 `DELETE` 证件行（审计日志保留 `doc_id`，不阻塞）；
  若需保留"该号曾注册过"用于风控，另建只含 `doc_no` + 时间的最小表。

## 已知边界

1. **15 位老号必须升位后再写入。** 15 位与 18 位是同一人，不升位会被 18 位 CHECK 拒绝。
2. **只覆盖居民身份证**：临时身份证、护照、港澳台居住证、外国人永居证均不在本表；需要时
   另建表，不要往本表加类型列后把必填字段放松。
3. **无证件人群**（未成年人、部分境外人士）不适用本表，不要用空号码占位。
4. **不保留换证历史**：换证覆盖有效期与签发机关，旧证信息不留存；若审计需要旧证记录，
   后续另建历史表或在审计中记快照。
5. **PII 备份与日志**：备份文件、CDC、慢查询日志与生产库同等敏感，加密与访问控制
   不能只在库上做。
6. **吊销/软删后重新登记**：`doc_no` 全局唯一且软删行仍占位，同号不能重新插入；
   物理清理后才会释放，需要永久拉黑时维护独立的最小风控表。
7. **号码大小写**：MSSQL 的 `doc_no` 使用 `Latin1_General_BIN2`；应用仍需在写入前把末位
   `x` 统一成 `X`，否则 `x` 会被 CHECK 拒绝。