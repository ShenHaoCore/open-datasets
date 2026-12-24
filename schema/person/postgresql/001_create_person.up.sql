-- person：自然人基础资料 + 联系方式 + 体征测量（PostgreSQL 13+）
--
-- 表：person（一人一行）→ person_contact（一人多号 / 多邮箱，一值一行）
--                      → person_measurement（量一次一行）
-- 视图：person_primary_contact（常用手机 + 邮箱）、person_current_measurement（最近一次测量）
--
-- 设计要点（DDL 不再逐处批注，看到陌生名字回这里）：
--   1. 联系方式和体征都是「一人多行」：塞进 person 列里只能加 mobile2 / email2，
--      或者只剩最后一次体重，所以拆表。
--   2. is_primary 由部分唯一索引保证同人同类型至多一个；换常用号要两步 UPDATE
--      （先置 FALSE 再置 TRUE），一条语句改两行会撞索引。
--   3. 表里只存原始测量值。BMI / 腰臀比 / 罩杯由应用算：公式是业务口径（儿童 BMI 看
--      百分位、孕妇不适用、罩杯分地区分品牌），写进表结构就成契约，改一次要重算存量。
--   4. bust_cm 是上胸围；underbust_cm 贴乳房下缘水平量一圈，只为算罩杯，不属于三围。
--   5. cup_ck 要求上胸围 > 下胸围，量反或填错直接拒，不硬算出 AA。
--   6. 视图取值：is_primary 优先，否则取最早录入；取不到为 NULL，人本身仍会列出
--      （不用内连接把人滤掉）。
--   7. 判断「是不是同一个人」：name_normalized + birth_date 只出候选、不做唯一约束；
--      确认重复后用 merged_into 让重复档指向主档（取主档加 WHERE merged_into IS NULL），
--      硬判据（证件号）刻意不在这张表里。merged_into 是自引用外键 NO ACTION：删主档前
--      要先 UPDATE 把它置 NULL；不用 SET NULL 是因为会与两处 ON DELETE CASCADE 构成
--      多重级联路径，SQL Server 直接拒绝建表。
--
-- 编码：UTF-8 无 BOM + LF（psql 直传字节，BOM 会被当成语句内容）。
-- 字段口径见文末 COMMENT ON；设计取舍见同目录 README.md。

BEGIN;

CREATE TABLE IF NOT EXISTS person (
    id                  BIGINT        GENERATED ALWAYS AS IDENTITY,
    person_no           VARCHAR(32)   NOT NULL,
    name                VARCHAR(64)   NOT NULL,
    name_normalized     VARCHAR(64)   NULL,
    sex                 SMALLINT      NOT NULL DEFAULT 0,
    birth_date          DATE          NULL,
    birth_precision     VARCHAR(8)    NOT NULL,
    merged_into         BIGINT        NULL,
    remark              VARCHAR(200)  NOT NULL DEFAULT '',
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

    CONSTRAINT person_pk       PRIMARY KEY (id),
    CONSTRAINT person_no_uk    UNIQUE (person_no),
    CONSTRAINT person_merged_fk
        FOREIGN KEY (merged_into) REFERENCES person (id),
    CONSTRAINT person_no_ck
        CHECK (person_no <> ''),
    CONSTRAINT person_name_ck
        CHECK (name <> ''),
    CONSTRAINT person_sex_ck
        CHECK (sex IN (0, 1, 2, 9)),
    CONSTRAINT person_birth_ck
        CHECK (birth_date IS NULL
               OR birth_date BETWEEN DATE '1900-01-01' AND DATE '2100-12-31'),
    CONSTRAINT person_birth_precision_ck
        CHECK (birth_precision IN ('day', 'month', 'year', 'unknown')),
    CONSTRAINT person_birth_sync_ck
        CHECK ((birth_date IS NULL) = (birth_precision = 'unknown')),
    CONSTRAINT person_birth_year_ck
        CHECK (birth_precision <> 'year'
               OR (EXTRACT(MONTH FROM birth_date) = 1
                   AND EXTRACT(DAY FROM birth_date) = 1)),
    CONSTRAINT person_birth_month_ck
        CHECK (birth_precision <> 'month'
               OR EXTRACT(DAY FROM birth_date) = 1),
    CONSTRAINT person_merged_self_ck
        CHECK (merged_into IS NULL OR merged_into <> id)
);

CREATE INDEX IF NOT EXISTS person_match_idx
    ON person (name_normalized, birth_date);

CREATE INDEX IF NOT EXISTS person_merged_into_idx
    ON person (merged_into)
    WHERE merged_into IS NOT NULL;

CREATE TABLE IF NOT EXISTS person_contact (
    id                  BIGINT        GENERATED ALWAYS AS IDENTITY,
    person_id           BIGINT        NOT NULL,
    contact_type        VARCHAR(16)   NOT NULL,
    contact_value       VARCHAR(128)  NOT NULL,
    is_primary          BOOLEAN       NOT NULL DEFAULT FALSE,
    remark              VARCHAR(100)  NOT NULL DEFAULT '',
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

    CONSTRAINT person_contact_person_fk
        FOREIGN KEY (person_id) REFERENCES person (id) ON DELETE CASCADE,
    CONSTRAINT person_contact_pk         PRIMARY KEY (id),
    CONSTRAINT person_contact_uk
        UNIQUE (person_id, contact_type, contact_value),
    CONSTRAINT person_contact_type_ck
        CHECK (contact_type IN ('mobile', 'landline', 'email', 'wechat', 'other')),
    CONSTRAINT person_contact_value_ck
        CHECK (contact_value <> ''),
    CONSTRAINT person_contact_email_ck
        CHECK (contact_type <> 'email' OR contact_value LIKE '%_@_%')
);

CREATE UNIQUE INDEX IF NOT EXISTS person_contact_primary_uk
    ON person_contact (person_id, contact_type)
    WHERE is_primary;

CREATE TABLE IF NOT EXISTS person_measurement (
    id                  BIGINT        GENERATED ALWAYS AS IDENTITY,
    person_id           BIGINT        NOT NULL,
    measured_on         DATE          NOT NULL,
    height_cm           NUMERIC(5,1)  NULL,
    weight_kg           NUMERIC(5,1)  NULL,
    bust_cm             NUMERIC(5,1)  NULL,
    waist_cm            NUMERIC(5,1)  NULL,
    hip_cm              NUMERIC(5,1)  NULL,
    underbust_cm        NUMERIC(5,1)  NULL,
    note                VARCHAR(200)  NOT NULL DEFAULT '',
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

    CONSTRAINT person_measurement_person_fk
        FOREIGN KEY (person_id) REFERENCES person (id) ON DELETE CASCADE,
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

CREATE OR REPLACE VIEW person_primary_contact AS
SELECT p.id AS person_id,
       p.person_no,
       p.name,
       (SELECT c.contact_value
          FROM person_contact c
         WHERE c.person_id = p.id
           AND c.contact_type = 'mobile'
         ORDER BY c.is_primary DESC, c.id
         LIMIT 1) AS mobile,
       (SELECT c.contact_value
          FROM person_contact c
         WHERE c.person_id = p.id
           AND c.contact_type = 'email'
         ORDER BY c.is_primary DESC, c.id
         LIMIT 1) AS email
  FROM person p;

CREATE OR REPLACE VIEW person_current_measurement AS
SELECT p.id AS person_id,
       m.measured_on,
       m.height_cm,
       m.weight_kg,
       m.bust_cm,
       m.underbust_cm,
       m.waist_cm,
       m.hip_cm
  FROM person p
  JOIN person_measurement m ON m.person_id = p.id
 WHERE m.measured_on = (SELECT MAX(x.measured_on)
                          FROM person_measurement x
                         WHERE x.person_id = p.id);

COMMENT ON TABLE person IS
    '自然人基础资料；一人一行。联系方式在 person_contact，身高体重三围在 person_measurement';
COMMENT ON COLUMN person.id IS '行标识；无业务含义，外部引用请用 person_no';
COMMENT ON COLUMN person.person_no IS '业务编号（工号 / 客户号 / 自编号），全局唯一，人可读';
COMMENT ON COLUMN person.name IS '姓名；不拆姓与名，中文、外文、少数民族姓名都放这里';
COMMENT ON COLUMN person.name_normalized IS
    '匹配用姓名（去空格、全半角与繁简统一，口径由应用定）；NULL 表示应用未给，查询回退 name';
COMMENT ON COLUMN person.sex IS 'ISO/IEC 5218：0 未知 / 1 男 / 2 女 / 9 未说明';
COMMENT ON COLUMN person.birth_date IS
    '出生日期；精度见 birth_precision，完全不知道时为 NULL，不要编造';
COMMENT ON COLUMN person.birth_precision IS
    '出生日期精度：day 精确到日 / month 只到月（日补 01）/ year 只到年（月日补 01）/ unknown 未知';
COMMENT ON COLUMN person.merged_into IS
    '重复档案已并入的那条 person.id；NULL 表示本行是主档，查询取主档加 WHERE merged_into IS NULL';
COMMENT ON COLUMN person.remark IS '备注；日期精度、特殊情况等自由说明';
COMMENT ON COLUMN person.created_at IS '创建时间';
COMMENT ON COLUMN person.updated_at IS '更新时间；由应用写入，本脚本不建触发器';

COMMENT ON TABLE person_contact IS
    '联系方式；一人多行，一个手机 / 一个邮箱记一行，数量不限';
COMMENT ON COLUMN person_contact.id IS '行标识';
COMMENT ON COLUMN person_contact.person_id IS '所属人；对应 person.id，删人时级联删除';
COMMENT ON COLUMN person_contact.contact_type IS
    '联系方式类型：mobile 手机 / landline 固定电话 / email 邮箱 / wechat 微信 / other 其他';
COMMENT ON COLUMN person_contact.contact_value IS
    '号码或地址原文；不做全局唯一，家人可共用座机、监护人可共用邮箱';
COMMENT ON COLUMN person_contact.is_primary IS
    '是否常用；同人同类型最多一个为 TRUE，由部分唯一索引保证';
COMMENT ON COLUMN person_contact.remark IS '备注，如「公司号码」「已停用」「仅接收短信」';
COMMENT ON COLUMN person_contact.created_at IS '写入时间';

COMMENT ON TABLE person_measurement IS
    '体征测量记录；一人多行，量一次记一行';
COMMENT ON COLUMN person_measurement.id IS '行标识';
COMMENT ON COLUMN person_measurement.person_id IS '所属人；对应 person.id，删人时级联删除';
COMMENT ON COLUMN person_measurement.measured_on IS '测量日期；同一人同一天只留一条，重测请覆盖当天记录';
COMMENT ON COLUMN person_measurement.height_cm IS '身高（厘米）；NULL 表示这次没量';
COMMENT ON COLUMN person_measurement.weight_kg IS '体重（千克）；NULL 表示这次没量';
COMMENT ON COLUMN person_measurement.bust_cm IS '胸围（厘米）；三围之一，男性也记这里，NULL 表示这次没量';
COMMENT ON COLUMN person_measurement.waist_cm IS '腰围（厘米）；三围之一，NULL 表示这次没量';
COMMENT ON COLUMN person_measurement.hip_cm IS '臀围（厘米）；三围之一，NULL 表示这次没量';
COMMENT ON COLUMN person_measurement.underbust_cm IS
    '下胸围（厘米）；紧贴乳房下缘量一圈，用于算罩杯，不属于三围';
COMMENT ON COLUMN person_measurement.note IS '备注，如「饭后测量」「穿鞋估算」';
COMMENT ON COLUMN person_measurement.created_at IS '写入时间';

COMMENT ON VIEW person_primary_contact IS
    '每人常用的手机与邮箱；没有联系方式的人这两列为 NULL，人本身仍会列出';
COMMENT ON VIEW person_current_measurement IS
    '每人最近一次测量，只给原始测量值；BMI / 罩杯等由应用按需计算';

COMMIT;
