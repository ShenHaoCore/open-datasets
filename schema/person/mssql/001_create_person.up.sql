-- person：自然人基础资料 + 联系方式 + 体征测量（SQL Server 2016 SP1+）
--
-- 表：dbo.person（一人一行）→ dbo.person_contact（一人多号 / 多邮箱，一值一行）
--                          → dbo.person_measurement（量一次一行）
-- 视图：person_primary_contact（常用手机 + 邮箱）、person_current_measurement（最近一次测量）
--
-- 设计要点（DDL 不再逐处批注，看到陌生名字回这里）：
--   1. 联系方式和体征都是「一人多行」：塞进 person 列里只能加 mobile2 / email2，
--      或者只剩最后一次体重，所以拆表。
--   2. person_contact_primary_uk 是过滤索引，保证同人同类型至多一个 is_primary；
--      换常用号要两步 UPDATE。过滤索引要求 QUOTED_IDENTIFIER 全程 ON（首行已打开；
--      sqlcmd 手工做 DML 要加 -I）。
--   3. 表里只存原始测量值。BMI / 腰臀比 / 罩杯由应用算：公式是业务口径（儿童 BMI 看
--      百分位、孕妇不适用、罩杯分地区分品牌），写进表结构就成契约，改一次要重算存量。
--   4. bust_cm 是上胸围；underbust_cm 贴乳房下缘水平量一圈，只为算罩杯，不属于三围。
--   5. cup_ck 要求上胸围 > 下胸围，量反或填错直接拒，不硬算出 AA。
--   6. 视图取值：is_primary 优先，否则取最早录入；取不到为 NULL，人本身仍会列出
--      （不用内连接把人滤掉）。
--   7. 判断「是不是同一个人」：name_normalized + birth_date 只出候选、不做唯一约束；
--      确认重复后用 merged_into 让重复档指向主档（取主档加 WHERE merged_into IS NULL），
--      硬判据（证件号）刻意不在这张表里。merged_into 是自引用外键 NO ACTION：删主档前
--      要先 UPDATE 把它置 NULL；不能用 SET NULL —— 会和两处 ON DELETE CASCADE 构成
--      多重级联路径，SQL Server 直接拒绝建表。
--   8. 视图的扩展属性不能按 level1type = 'TABLE' 注册，先按 OBJECT_ID(..., 'U') 判类型。
--
-- 与 postgresql/ 一一对应，只有类型差异：NVARCHAR←→VARCHAR、DECIMAL(5,1)←→NUMERIC(5,1)、
-- DATETIMEOFFSET(0)←→TIMESTAMPTZ、IDENTITY(1,1)←→GENERATED AS IDENTITY、BIT←→BOOLEAN。
--
-- 编码：必须 UTF-8 with BOM。sqlcmd -i 按系统 ACP 解码，无 BOM 的中文会静默整批丢弃
-- （exit 0、无消息、零落库），扩展属性里的中文同样依赖这一点。
-- 字段口径见文末扩展属性段；设计取舍见同目录 README.md。

SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
SET ANSI_PADDING ON;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;
BEGIN TRANSACTION;

IF OBJECT_ID(N'dbo.person', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.person (
        id                  BIGINT            NOT NULL IDENTITY(1, 1),
        person_no           NVARCHAR(32)      NOT NULL,
        name                NVARCHAR(64)      NOT NULL,
        name_normalized     NVARCHAR(64)      NULL,
        sex                 SMALLINT          NOT NULL DEFAULT (0),
        birth_date          DATE              NULL,
        birth_precision     NVARCHAR(8)       NOT NULL,
        merged_into         BIGINT            NULL,
        remark              NVARCHAR(200)     NOT NULL DEFAULT (N''),
        created_at          DATETIMEOFFSET(0) NOT NULL DEFAULT (SYSUTCDATETIME()),
        updated_at          DATETIMEOFFSET(0) NOT NULL DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT person_pk       PRIMARY KEY (id),
        CONSTRAINT person_no_uk    UNIQUE (person_no),
        CONSTRAINT person_merged_fk
            FOREIGN KEY (merged_into) REFERENCES dbo.person (id),
        CONSTRAINT person_no_ck
            CHECK (person_no <> N''),
        CONSTRAINT person_name_ck
            CHECK (name <> N''),
        CONSTRAINT person_sex_ck
            CHECK (sex IN (0, 1, 2, 9)),
        CONSTRAINT person_birth_ck
            CHECK (birth_date IS NULL
                   OR birth_date BETWEEN '1900-01-01' AND '2100-12-31'),
        CONSTRAINT person_birth_precision_ck
            CHECK (birth_precision IN (N'day', N'month', N'year', N'unknown')),
        CONSTRAINT person_birth_sync_ck
            CHECK (CASE WHEN birth_date IS NULL THEN 1 ELSE 0 END
                   = CASE WHEN birth_precision = N'unknown' THEN 1 ELSE 0 END),
        CONSTRAINT person_birth_year_ck
            CHECK (birth_precision <> N'year'
                   OR (MONTH(birth_date) = 1 AND DAY(birth_date) = 1)),
        CONSTRAINT person_birth_month_ck
            CHECK (birth_precision <> N'month' OR DAY(birth_date) = 1),
        CONSTRAINT person_merged_self_ck
            CHECK (merged_into IS NULL OR merged_into <> id)
    );
END
GO

IF OBJECT_ID(N'dbo.person_contact', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.person_contact (
        id                  BIGINT            NOT NULL IDENTITY(1, 1),
        person_id           BIGINT            NOT NULL,
        contact_type        NVARCHAR(16)      NOT NULL,
        contact_value       NVARCHAR(128)     NOT NULL,
        is_primary          BIT               NOT NULL DEFAULT (0),
        remark              NVARCHAR(100)     NOT NULL DEFAULT (N''),
        created_at          DATETIMEOFFSET(0) NOT NULL DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT person_contact_person_fk
            FOREIGN KEY (person_id) REFERENCES dbo.person (id)
            ON DELETE CASCADE,
        CONSTRAINT person_contact_pk         PRIMARY KEY (id),
        CONSTRAINT person_contact_uk
            UNIQUE (person_id, contact_type, contact_value),
        CONSTRAINT person_contact_type_ck
            CHECK (contact_type IN (N'mobile', N'landline', N'email',
                                    N'wechat', N'other')),
        CONSTRAINT person_contact_value_ck
            CHECK (contact_value <> N''),
        CONSTRAINT person_contact_email_ck
            CHECK (contact_type <> N'email'
                   OR contact_value LIKE N'%_@_%')
    );
END
GO

IF OBJECT_ID(N'dbo.person_measurement', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.person_measurement (
        id                  BIGINT            NOT NULL IDENTITY(1, 1),
        person_id           BIGINT            NOT NULL,
        measured_on         DATE              NOT NULL,
        height_cm           DECIMAL(5,1)      NULL,
        weight_kg           DECIMAL(5,1)      NULL,
        bust_cm             DECIMAL(5,1)      NULL,
        waist_cm            DECIMAL(5,1)      NULL,
        hip_cm              DECIMAL(5,1)      NULL,
        underbust_cm        DECIMAL(5,1)      NULL,
        note                NVARCHAR(200)     NOT NULL DEFAULT (N''),
        created_at          DATETIMEOFFSET(0) NOT NULL DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT person_measurement_person_fk
            FOREIGN KEY (person_id) REFERENCES dbo.person (id)
            ON DELETE CASCADE,
        CONSTRAINT person_measurement_pk        PRIMARY KEY (id),
        CONSTRAINT person_measurement_uk        UNIQUE (person_id, measured_on),
        CONSTRAINT person_measurement_height_ck
            CHECK (height_cm IS NULL OR height_cm BETWEEN 30 AND 260),
        CONSTRAINT person_measurement_weight_ck
            CHECK (weight_kg IS NULL OR weight_kg BETWEEN 1 AND 500),
        CONSTRAINT person_measurement_bust_ck
            CHECK (bust_cm IS NULL OR bust_cm BETWEEN 30 AND 200),
        CONSTRAINT person_measurement_waist_ck
            CHECK (waist_cm IS NULL OR waist_cm BETWEEN 20 AND 300),
        CONSTRAINT person_measurement_hip_ck
            CHECK (hip_cm IS NULL OR hip_cm BETWEEN 30 AND 200),
        CONSTRAINT person_measurement_underbust_ck
            CHECK (underbust_cm IS NULL OR underbust_cm BETWEEN 40 AND 200),
        CONSTRAINT person_measurement_cup_ck
            CHECK (bust_cm IS NULL OR underbust_cm IS NULL
                   OR bust_cm > underbust_cm),
        CONSTRAINT person_measurement_value_ck
            CHECK (height_cm IS NOT NULL
                   OR weight_kg IS NOT NULL
                   OR bust_cm IS NOT NULL
                   OR waist_cm IS NOT NULL
                   OR hip_cm IS NOT NULL
                   OR underbust_cm IS NOT NULL)
    );
END
GO

COMMIT TRANSACTION;
GO

IF NOT EXISTS (SELECT 1
                 FROM sys.indexes
                WHERE name = N'person_contact_primary_uk'
                  AND object_id = OBJECT_ID(N'dbo.person_contact'))
    CREATE UNIQUE INDEX person_contact_primary_uk
        ON dbo.person_contact (person_id, contact_type)
        WHERE is_primary = 1;
GO

IF NOT EXISTS (SELECT 1
                 FROM sys.indexes
                WHERE name = N'person_match_idx'
                  AND object_id = OBJECT_ID(N'dbo.person'))
    CREATE INDEX person_match_idx ON dbo.person (name_normalized, birth_date);
GO

IF NOT EXISTS (SELECT 1
                 FROM sys.indexes
                WHERE name = N'person_merged_into_idx'
                  AND object_id = OBJECT_ID(N'dbo.person'))
    CREATE INDEX person_merged_into_idx ON dbo.person (merged_into)
        WHERE merged_into IS NOT NULL;
GO

CREATE OR ALTER VIEW dbo.person_primary_contact AS
SELECT p.id AS person_id,
       p.person_no,
       p.name,
       (SELECT TOP 1 c.contact_value
          FROM dbo.person_contact c
         WHERE c.person_id = p.id
           AND c.contact_type = N'mobile'
         ORDER BY c.is_primary DESC, c.id) AS mobile,
       (SELECT TOP 1 c.contact_value
          FROM dbo.person_contact c
         WHERE c.person_id = p.id
           AND c.contact_type = N'email'
         ORDER BY c.is_primary DESC, c.id) AS email
  FROM dbo.person p;
GO

CREATE OR ALTER VIEW dbo.person_current_measurement AS
SELECT p.id AS person_id,
       m.measured_on,
       m.height_cm,
       m.weight_kg,
       m.bust_cm,
       m.underbust_cm,
       m.waist_cm,
       m.hip_cm
  FROM dbo.person p
  JOIN dbo.person_measurement m ON m.person_id = p.id
 WHERE m.measured_on = (SELECT MAX(x.measured_on)
                          FROM dbo.person_measurement x
                         WHERE x.person_id = p.id);
GO

DECLARE @docs TABLE (tbl SYSNAME, col SYSNAME NULL, descr NVARCHAR(500));

INSERT INTO @docs (tbl, col, descr) VALUES
    (N'person', NULL,
     N'自然人基础资料；一人一行。联系方式在 person_contact，'
     + N'身高体重三围在 person_measurement'),
    (N'person', N'id', N'行标识；无业务含义，外部引用请用 person_no'),
    (N'person', N'person_no', N'业务编号（工号 / 客户号 / 自编号），全局唯一，人可读'),
    (N'person', N'name', N'姓名；不拆姓与名，中文、外文、少数民族姓名都放这里'),
    (N'person', N'name_normalized',
     N'匹配用姓名（去空格、全半角与繁简统一，口径由应用定）；'
     + N'NULL 表示应用未给，查询时回退 name'),
    (N'person', N'sex', N'ISO/IEC 5218：0 未知 / 1 男 / 2 女 / 9 未说明'),
    (N'person', N'birth_date',
     N'出生日期；精度见 birth_precision，完全不知道时为 NULL，不要编造'),
    (N'person', N'birth_precision',
     N'出生日期精度：day 精确到日 / month 只到月（日补 01）/ '
     + N'year 只到年（月日补 01）/ unknown 未知'),
    (N'person', N'merged_into',
     N'重复档案已并入的那条 person.id；NULL 表示本行是主档，'
     + N'查询取主档加 WHERE merged_into IS NULL'),
    (N'person', N'remark', N'备注；日期精度、特殊情况等自由说明'),
    (N'person', N'created_at', N'创建时间'),
    (N'person', N'updated_at', N'更新时间；由应用写入，本脚本不建触发器'),
    (N'person_contact', NULL, N'联系方式；一人多行，一个手机 / 一个邮箱记一行，数量不限'),
    (N'person_contact', N'id', N'行标识'),
    (N'person_contact', N'person_id', N'所属人；对应 person.id，删人时级联删除'),
    (N'person_contact', N'contact_type',
     N'联系方式类型：mobile 手机 / landline 固定电话 / email 邮箱 / '
     + N'wechat 微信 / other 其他'),
    (N'person_contact', N'contact_value', N'号码或地址原文；不做全局唯一，家人可共用座机、监护人可共用邮箱'),
    (N'person_contact', N'is_primary', N'是否常用；同人同类型最多一个为 1，由过滤唯一索引保证'),
    (N'person_contact', N'remark', N'备注，如「公司号码」「已停用」「仅接收短信」'),
    (N'person_contact', N'created_at', N'写入时间'),
    (N'person_measurement', NULL, N'体征测量记录；一人多行，量一次记一行'),
    (N'person_measurement', N'id', N'行标识'),
    (N'person_measurement', N'person_id', N'所属人；对应 person.id，删人时级联删除'),
    (N'person_measurement', N'measured_on', N'测量日期；同一人同一天只留一条，重测请覆盖当天记录'),
    (N'person_measurement', N'height_cm', N'身高（厘米）；NULL 表示这次没量'),
    (N'person_measurement', N'weight_kg', N'体重（千克）；NULL 表示这次没量'),
    (N'person_measurement', N'bust_cm', N'胸围（厘米）；三围之一，男性也记这里，NULL 表示这次没量'),
    (N'person_measurement', N'waist_cm', N'腰围（厘米）；三围之一，NULL 表示这次没量'),
    (N'person_measurement', N'hip_cm', N'臀围（厘米）；三围之一，NULL 表示这次没量'),
    (N'person_measurement', N'underbust_cm', N'下胸围（厘米）；紧贴乳房下缘量一圈，用于算罩杯，不属于三围'),
    (N'person_measurement', N'note', N'备注，如「饭后测量」「穿鞋估算」'),
    (N'person_measurement', N'created_at', N'写入时间'),
    (N'person_primary_contact', NULL, N'每人常用的手机与邮箱；没有联系方式的人这两列为 NULL，人本身仍会列出'),
    (N'person_current_measurement', NULL,
     N'每人最近一次测量，只给原始测量值；BMI / 罩杯等由应用按需计算');

DECLARE @tbl SYSNAME, @col SYSNAME, @descr NVARCHAR(500), @objtype NVARCHAR(8);
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT tbl, col, descr FROM @docs;
OPEN c;
FETCH NEXT FROM c INTO @tbl, @col, @descr;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF @col IS NULL
    BEGIN
        SET @objtype = CASE WHEN OBJECT_ID(N'dbo.' + @tbl, N'U') IS NOT NULL
                            THEN N'TABLE' ELSE N'VIEW' END;
        IF NOT EXISTS (
            SELECT 1 FROM sys.extended_properties
            WHERE major_id = OBJECT_ID(N'dbo.' + @tbl)
              AND minor_id = 0 AND name = N'MS_Description'
        )
            EXEC sys.sp_addextendedproperty
                @name = N'MS_Description', @value = @descr,
                @level0type = N'SCHEMA', @level0name = N'dbo',
                @level1type = @objtype,  @level1name = @tbl;
    END
    ELSE
    BEGIN
        IF NOT EXISTS (
            SELECT 1 FROM sys.extended_properties ep
            INNER JOIN sys.columns sc
                ON sc.object_id = ep.major_id AND sc.column_id = ep.minor_id
            WHERE ep.major_id = OBJECT_ID(N'dbo.' + @tbl)
              AND ep.name = N'MS_Description'
              AND sc.name = @col
        )
            EXEC sys.sp_addextendedproperty
                @name = N'MS_Description', @value = @descr,
                @level0type = N'SCHEMA', @level0name = N'dbo',
                @level1type = N'TABLE',  @level1name = @tbl,
                @level2type = N'COLUMN', @level2name = @col;
    END
    FETCH NEXT FROM c INTO @tbl, @col, @descr;
END
CLOSE c;
DEALLOCATE c;
GO
