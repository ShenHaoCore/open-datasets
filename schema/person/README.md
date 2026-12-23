# person

存人的基础资料、联系方式和身高体重三围。三张表，表里只有量出来的原始值。

```
person                    一人一行
  ├─ person_contact       一人多行，一个手机 / 一个邮箱记一行
  └─ person_measurement   一人多行，量一次记一行
```

## 表

| 表 | 存什么 | 关键约束 |
|---|---|---|
| `person` | 编号、姓名、性别、生日（带精度）、匹配姓名、合并指向 | `person_no` 唯一；`merged_into` 自引用 |
| `person_contact` | 类型 + 号码/地址，标出常用号 | 同人同类型同值不可重复；同人同类型最多一个常用 |
| `person_measurement` | 测量日期 + 身高 / 体重 / 三围 / 下胸围 | 同一人同一天只留一条；至少填一个指标 |

两个视图：

- `person_primary_contact` — 每人常用的手机与邮箱，列表页直接用。
- `person_current_measurement` — 每人最近一次测量，只带原始值。

## 和 `schema/identity_document` 的关系

**并列的两套 schema，不合并、不建外键。** 这张表回答"这个人叫什么、怎么联系、多高多重"，
`identity_document` 回答"凭什么证明他是他"（证件号密文、访问审计、号码禁改）。

不合并的理由：两者合规等级差一个量级。`person` 的内容可以出现在样例数据、测试库、
导出报表里；`identity_document` 连脱敏样例都不该进仓库。一旦放在同一 schema，
"能读 `person` 的账号"通过一条 join 就能摸到证件表，权限边界会变成靠自觉。
需要跨两者查，在应用层用 `subject_id` ↔ `person_no` 映射，库层不给捷径。

## 判断是不是同一个人

`person` 加了三个字段（`name_normalized` / `birth_precision` / `merged_into`），
但它们**只解决「找出候选」和「记下结论」，不解决「自动定人」**。三层要分清：

| 层级 | 判据 | 这套表能给什么 |
|---|---|---|
| 同一条记录 | `id` | 直接命中 |
| 同一份档案 | `person_no`（唯一） | 直接命中，但只在本系统内有效 |
| 同一个自然人 | 证件号、社保号、员工号这类强标识 | **给不了**，本表刻意不存证件号 |

`person_no` 保证的是「这份档案只有一个」，不是「这个人是唯一的」。同一个人录两遍，
两个编号各自都唯一。

### 三个新字段分别干什么

| 字段 | 作用 | 不做什么 |
|---|---|---|
| `name_normalized` | 去空格 / 全半角 / 繁简后的姓名，供匹配 | 不唯一、不由库生成；空时回退 `name` |
| `birth_precision` | 标记日期精度（日 / 月 / 年） | 不阻止「只知年份」，只让它不冒充 1 月 1 日 |
| `merged_into` | 确认重复后，让重复档指向保留的主档 | 不自动合并，只记结论 |

`birth_precision` 的取值和配套约束：

| 值 | `birth_date` | 含义 |
|---|---|---|
| `day` | 必须非空 | 精确到日 |
| `month` | 必须非空，日必须是 01 | 只知年月 |
| `year` | 必须非空，月日必须是 01-01 | 只知年份 |
| `unknown` | 必须为 NULL | 完全不知道，别编造 |

它 `NOT NULL` 且**没有默认值**，这是故意的：给了默认值，写代码的人就不会看它，
「只知年份」那批人最后要么被存成 1 月 1 日、要么被拒。精度必须显式表态。

### 找候选：按顺序查，越靠前越可信

```sql
-- 1) 有业务编号：直接命中
SELECT id, person_no, name FROM person
 WHERE person_no = :person_no AND merged_into IS NULL;

-- 2) 手机 / 邮箱反查（一人多号所以是 IN，要去重）
SELECT DISTINCT p.id, p.person_no, p.name, p.birth_date
  FROM person p JOIN person_contact c ON c.person_id = p.id
 WHERE c.contact_type IN ('mobile', 'email')
   AND c.contact_value IN (:phone, :email)
   AND p.merged_into IS NULL;

-- 3) 弱标识（姓名 + 生日 + 性别）：只出候选，交给人确认
SELECT id, person_no, name, sex, birth_date, birth_precision
  FROM person
 WHERE COALESCE(name_normalized, name) = :name_normalized
   AND (birth_date = :birth_date OR birth_precision = 'unknown')
   AND merged_into IS NULL;
```

第 3 步**只返回候选，绝不自动合并**。姓名 + 生日在几万人的库里必然撞——`张伟` 这种名字
一个城市就有几千个，双胞胎的生日性别完全一样，而「只知年份」那批人按 `YYYY-01-01` 存，
本身就互撞。

### 确认重复后怎么收口

```sql
-- 保留 P-0001，把重复档 P-0004 指向它
UPDATE person SET merged_into = (SELECT id FROM person WHERE person_no = 'P-0001')
 WHERE person_no = 'P-0004';

-- 之后取主档一律加过滤，别漏
SELECT * FROM person WHERE merged_into IS NULL;
```

`merged_into` 是自引用外键，用 **NO ACTION**（不是 `SET NULL`）——SQL Server 会以
「多重级联路径」拒绝在自引用外键上写 `SET NULL`（表上已有两处 `ON DELETE CASCADE`）。
所以删主档前必须先解除引用：

```sql
UPDATE person SET merged_into = NULL WHERE merged_into = :id;
DELETE FROM person WHERE id = :id;
```

重复档不会被连带删除，只是回到「独立档案」状态——档案不能因为主档没了就消失。

### 为什么不在这个表里加证件号

| 做法 | 问题 |
|---|---|
| 加 `id_card_no` 一列 | 护照、社保号、员工号放哪？加第二列就退化成 `mobile2` / `email2` 那个坑 |
| 加 `id_card_hash` + 唯一约束 | 与 `schema/identity_document` 重复，还把高敏数据的权限问题拖进这张表 |
| 加 `person_key` 键表 | **正解**，但那是第四张表，不是「给 `person` 加字段」；需要的话单独说 |

真要靠强标识定人，正确形状是 `person_key(person_id, key_type, key_hash)` 加
`UNIQUE (key_type, key_hash)`，思路与 `identity_document` 的 HMAC 盲索引一致。
现在这套表只做「档案管理」，不做「身份认证」。

## 常用操作

```sql
-- 建一个人（birth_precision 必填、无默认值：日期精度必须明说，见下方「判断同一人」）
INSERT INTO person (person_no, name, sex, birth_date, birth_precision)
VALUES ('P-0001', '张三', 1, '1990-05-20', 'day');

-- 加联系方式，数量不限
INSERT INTO person_contact (person_id, contact_type, contact_value, is_primary)
VALUES (1, 'mobile', '13800138000', TRUE),
       (1, 'mobile', '13900139000', FALSE),
       (1, 'email',  'zhangsan@example.com', TRUE);

-- 列表页：姓名 + 常用手机 + 常用邮箱
SELECT * FROM person_primary_contact ORDER BY person_no;

-- 换常用号：先把旧的取消，再置新的（两步都必需，见下方约束）
UPDATE person_contact SET is_primary = FALSE
 WHERE person_id = 1 AND contact_type = 'mobile' AND is_primary;
UPDATE person_contact SET is_primary = TRUE
 WHERE person_id = 1 AND contact_type = 'mobile' AND contact_value = '13900139000';

-- 记一次测量（六个指标都可以只填一部分，按当天量了哪些填哪些）
INSERT INTO person_measurement (person_id, measured_on, height_cm, weight_kg,
                                bust_cm, waist_cm, hip_cm, underbust_cm)
VALUES (1, CURRENT_DATE, 172.5, 68.4, 96.0, 82.5, 97.0, 81.0);

-- 当前身高体重三围（原始值，BMI 等由应用算，见下一节）
SELECT * FROM person_current_measurement WHERE person_id = 1;

-- 某人的历史曲线
SELECT measured_on, weight_kg
  FROM person_measurement
 WHERE person_id = 1 AND weight_kg IS NOT NULL
 ORDER BY measured_on;

-- 重测覆盖当天（有唯一约束，所以用 upsert）
INSERT INTO person_measurement (person_id, measured_on, weight_kg)
VALUES (1, CURRENT_DATE, 67.9)
ON CONFLICT (person_id, measured_on)
DO UPDATE SET weight_kg = EXCLUDED.weight_kg;
```

SQL Server 没有 `ON CONFLICT`，重测改成先 `UPDATE`，受影响 0 行再 `INSERT`；或者合并成
`MERGE`。

## 手机和邮箱为什么单独一张表

一人不止一个号：一个常用手机、一个备用号、一个工作邮箱、一个私人邮箱。放进 `person`
的列里只能存一个，第二个号就没地方放，只能加 `mobile2`、`email2`，加到第三次表结构就崩了。
拆成 `person_contact` 后数量不限，还能标出哪个是常用号。

`contact_type` 取值：`mobile` 手机 / `landline` 固定电话 / `email` 邮箱 / `wechat` 微信 /
`other` 其他。要加「传真」「企业微信」，改一处 CHECK 即可。

两条约束值得注意：

- **`(person_id, contact_type, contact_value)` 唯一**，防同一个人把同一个号录两遍。
- **同人同类型最多一个 `is_primary`**，由部分唯一索引（SQL Server 是过滤索引）保证。
  代价是换常用号必须两步走：先取消旧的，再置新的，一条 `UPDATE` 同时置两个会撞索引。

**`contact_value` 刻意不做全局唯一**。座机可能是全家共用，未成年人填的是监护人邮箱，
强制唯一会把合法的重复数据挡在外面。要「一个号只能属于一个人」，那是业务规则，在应用层判。

**如果确定每人只有一个手机一个邮箱**，把 `person_contact` 删掉，在 `person` 上加
`mobile`、`email` 两列即可；反过来，先建表后想合并会丢数据，所以默认按多的来。

## 身高体重三围为什么单独一张表

体重会变。放在 `person` 上只能存最后一次，想回答「他去年多重」就没有数据了。拆出测量表，
历史自然留下；要当前值查最近一条，视图已经封装好。

三围同理：量体围度本身就是「一次量一组」，而且经常只量其中一两项（比如复诊只量腰围），
跟身高体重量在同一条记录上最省事，也保证了「同一天的数据是同一时刻的」。

**如果确定只要最新值、不要历史**，把 `person_measurement` 删掉，在 `person` 上加
`height_cm`、`weight_kg` 两列即可，其余部分不用动。

## 三围怎么存

| 列 | 中文 | 说明 |
|---|---|---|
| `bust_cm` | 胸围 | 男性也记这里，就是胸围；不另建 `chest_cm` |
| `waist_cm` | 腰围 | 与「体检腰围」同义，取最细处 |
| `hip_cm` | 臀围 | 取最丰满处 |
| `underbust_cm` | 下胸围 | **不属于三围**，只为算罩杯；紧贴乳房下缘水平量一圈 |

- 六项**互相独立、都可为 NULL**：允许只量腰围，也允许只量下胸围；但一条记录至少要有一项，
  否则整条没有信息量，CHECK 会拒。
- 取值范围：胸围 / 臀围 / 下胸围 `30–200`（下胸围下限按 40 收），腰围 `20–300`（腰围放宽是
  因为腹水、严重肥胖确实会超 200，卡死会拒掉真实数据；这是防手滑输错，不是体检标准）。
- `waist_cm` 早于三围一起就存在，没有改名，避免已有数据和应用代码跟着动。
- 测量口径（贴身量、呼气末、是否穿鞋）库层不管，写进 `note`。真要严格到「同一测量员、
  同一时间点」，那是体测流程的事，不是表结构能解决的。

## 派生指标不落库

表里只有量出来的六个值。BMI、腰臀比、腰高比、BRI、底围、罩杯**一律由应用算**——库不落盘，
视图里也不算。理由不是「少写几行 SQL」：

| 原因 | 具体后果 |
|---|---|
| 公式是业务口径，不是数据结构 | 儿童 BMI 看百分位、孕妇不适用；罩杯分地区分品牌 |
| 生成列改不动 | 改表达式要 `DROP COLUMN` 加 `ADD`，还要重算存量；公式被冻成契约 |
| 挡掉正常写入 | 生成列只读，`INSERT INTO t SELECT *` 回灌直接失败，必须逐列写清单 |
| 把库绑死在一种实现上 | 两套方言各写一遍，还要处理 `POWER()` 精度、生成列不能嵌套这类差异 |

代价也说清楚：按 BMI 排序或筛人，库侧没有索引可用，得先算再排。真到那一步，另建一张结果表
或物化视图即可，不用回头改这三张表的定义。

**应用侧参考实现**（口径抄这里，别各写各的）：

| 指标 | 公式 | 需要哪几项 | 常用参考口径 |
|---|---|---|---|
| BMI | 体重 ÷ 身高² | 身高、体重 | 中国标准：<18.5 偏瘦 / 18.5–23.9 正常 / 24–27.9 超重 / ≥28 肥胖 |
| WHR | 腰围 ÷ 臀围 | 腰、臀 | WHO 中心性肥胖：男 ≥0.90、女 ≥0.85 |
| WHtR | 腰围 ÷ 身高 | 腰、身高 | ≥0.5 即「腰围超过身高一半」，风险升高 |
| BRI | 364.2 − 365.5 × √(1 − (腰围 ÷ (π×身高))²) | 腰、身高 | 无统一切点，多数研究按四分位比较 |
| 底围 | 下胸围就近取整到 5 的倍数 | 下胸围 | 68–72 → 70、73–77 → 75 |
| 罩杯 | 上胸围 − 下胸围，2.5cm 一档 | 上胸围、下胸围 | 见下一节 |

三条实现要点：

- **缺项返回 NULL，不要返回 0**：只量了胸围时 BMI 没有意义，别让它算成 0 混进平均值。
- **BRI 要守卫**：腰围 ≥ π×身高 时根号内为负，直接算会抛异常（身高 30、腰围 300 这类录错值）。
  这种情况返回 NULL，别让整批导入挂掉。
- **别把结果写回这三张表**：它们只收原始测量值。要缓存计算结果，另建表或物化视图，不污染事实表。

算过但没写进去的：ABSI、锥度指数（要人群参照表才能换算 z 分数）、体脂率（需颈围，
误差 ±4–5 个百分点）、体型分类（服装口径，边界各家不一）。要就在应用层加。

## 罩杯怎么算

罩杯不是「胸围多大」，而是**上胸围减下胸围的差值**。两个数都量了才算得出来，缺一个就是 NULL。

差值 2.5cm 一档，每档向两边各放 1.25cm 容差——量体本身有误差，卡死整数档会把人分错：

| 差值（cm） | 罩杯 | | 差值（cm） | 罩杯 |
|---|---|---|---|---|
| < 6.25 | NULL | | 16.25 – 18.74 | D |
| 6.25 – 8.74 | AA | | 18.75 – 21.24 | E |
| 8.75 – 11.24 | A | | 21.25 – 23.74 | F |
| 11.25 – 13.74 | B | | 23.75 – 26.24 | G |
| 13.75 – 16.24 | C | | ≥ 26.25 | H |

底围跟着下胸围走：就近取整到 5 的倍数（68–72 → 70、73–77 → 75），再和字母拼成 `75B`。
差值和底围都是应用现算的，库里只有 `bust_cm` 与 `underbust_cm` 两个原始数。

按这套口径算出来的几组：

| 上胸围 | 下胸围 | 差值 | 底围 | 罩杯 | 尺码 |
|---|---|---|---|---|---|
| 87.5 | 80.0 | 7.5 | 80 | AA | `80AA` |
| 90.0 | 80.0 | 10.0 | 80 | A | `80A` |
| 84.0 | 72.0 | 12.0 | 70 | B | `70B` |
| 85.5 | 73.0 | 12.5 | 75 | B | `75B` |
| 96.0 | 81.0 | 15.0 | 80 | C | `80C` |
| 99.0 | 81.0 | 18.0 | 80 | D | `80D` |
| 101.0 | 81.0 | 20.0 | 80 | E | `80E` |
| 84.0 | 80.0 | 4.0 | 80 | NULL | —— |

**三条必须知道的限制**：

1. **同一组数，不同品牌版型能差一个杯。** 算出来的是换算结果，不是「她穿 75B」这个事实；
   电商尺码建议不能拿它直接顶替试穿。
2. **各国字母不通用。** 美码有 DDD/G，英码是 DD/E 体系，日码普遍偏小半档到一档。所以两个原始数
   都留在表里：要别的口径就按差值自己换算，别指望字母能跨地区通用。
3. **上胸围的姿势影响极大。** 直立量比前倾 45° 量小 3–5cm，正好一个杯。同一个人不同日期差
   一个杯是正常的——这正是「量一次一行」而不是「人身上一个字段」的理由。口径（直立 / 前倾、
   穿不穿内衣、呼气末）写进 `note`。

另外 `bust_cm` 与 `underbust_cm` 之间有 `bust > underbust` 的 CHECK：量反或填错直接拒，不会
悄悄算出一个诡异的 AA。男性、儿童通常落到 NULL 或 AA，别用于业务判断。

## 字段口径

- `sex`：ISO/IEC 5218，`0` 未知 / `1` 男 / `2` 女 / `9` 未说明。用整数是为了排序和统计稳定，
  显示文案由应用决定。
- `birth_date` + `birth_precision`：日期精度不再靠 `remark` 约定，改由 `birth_precision`
  显式声明（`day` / `month` / `year` / `unknown`）。只知年份时存 `YYYY-01-01` 并标 `year`，
  CHECK 保证标记与日期自洽。没有把年月日拆成三列：单列 `DATE` 加精度标记，既不用编造日期，
  也不必改已有用法。
- `person_no`：业务编号（工号 / 客户号 / 自编号），由应用给。它唯一，`id` 只是行标识。
- `contact_value`：存原文，不规范化。邮箱大小写、手机号里的空格和 `-` 由应用在写入前清理，
  否则 `138 0013 8000` 和 `13800138000` 会绕过唯一约束变成两条。注意两边口径不同：SQL Server
  默认不区分大小写，`A@B.com` 与 `a@b.com` 会撞唯一约束；PostgreSQL 区分，会存成两条。
  统一在应用里转小写可以抹平这个差异。
- `is_primary`：只用于「默认打哪个号」，不是必填。全为 0 时视图退化成取录入最早的一条。
- `updated_at`：由应用在 UPDATE 时写入，脚本**没有建触发器**，避免和应用写入冲突。
  `person_contact` 没有 `updated_at`，改号就是删一行加一行，比盯住时间戳简单。

## 应用方式

```bash
# PostgreSQL（脚本为 UTF-8 无 BOM + LF）
psql -h 127.0.0.1 -U postgres -d yourdb -f postgresql/001_create_person.up.sql

# SQL Server（脚本为 UTF-8 带 BOM + CRLF，不要加 -I / -f）
sqlcmd -S localhost -E -d yourdb -b -i mssql/001_create_person.up.sql
```

SQL Server 那份**必须保留 BOM**：`sqlcmd -i` 按系统代码页解码输入文件，UTF-8 无 BOM 的中文
脚本会被整批静默丢弃（exit 0、无消息、零落库）。`.gitattributes` 已为 `schema/*/mssql/*.sql`
放行 `text eol=crlf`，不会被归一化掉。

两份脚本都可重复执行（`CREATE TABLE IF NOT EXISTS` / `IF OBJECT_ID(...) IS NULL` /
`CREATE OR REPLACE VIEW` / `CREATE OR ALTER VIEW`）。

**SQL Server 的过滤索引对 DML 有要求**：`person_contact` 上有 `WHERE is_primary = 1` 的唯一
索引，对它做增删改时必须 `SET QUOTED_IDENTIFIER ON`。脚本首行已自行打开；用 `sqlcmd` 手工做
DML 要加 `-I`（SSMS / ADO.NET / ODBC 默认就是 ON，不会遇到）。

## 已知边界

- **不留历史版本**：改姓名、改生日直接覆盖，没有变更审计。需要的话加一张
  `person_history`，或在业务库开审计。
- **指标是固定列**：身高、体重、胸围、腰围、臀围、下胸围，没有第七个。要存血压、血糖、体脂率、
  肩宽袖长，要么继续加列，要么改成「指标字典 + 长表」——那时复杂度会明显上升，先确认真的需要。
- **不算派生值**：BMI、腰臀比、罩杯都不在库里，查询侧要自己算（口径见上文）。所以也没有
  按 BMI 建索引这回事。
- **联系方式不分「归属」**：没法记录「这个号是公司给的、离职要回收」，只能写在 `remark`。
- **删除即物理删除**：`DELETE FROM person` 会连带删掉此人的联系方式和测量记录（外键
  `ON DELETE CASCADE`）。合规场景要求留档的话，改成 `deleted_at` 软删除。
- **判定同一人只到候选级**：本表没有证件号这类强标识，`name_normalized` + `birth_date`
  只能出候选，最终得靠人确认。要硬判必须加 `person_key` 键表（见上文）。
- **`name_normalized` 库不维护**：应用写入，去空格 / 全半角 / 繁简 / 拼音的口径由应用定，
  库只存不算。忘了写就退化成拿 `name` 比对，召回会掉。
- **不做校验之外的事**：没有触发器、没有分区、没有权限模型。它就是三张表。
