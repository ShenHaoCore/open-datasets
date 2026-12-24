-- countries：国家/地区主数据（PostgreSQL 13+）
--
-- 表：countries（一行一个国家/地区）
--
-- 设计要点（正文 DDL 不再逐处注释，看到陌生名字回这里）：
--   1. 主键 iso2 是 ISO 3166-1 alpha-2；iso3 / ccn3 可空，非空时全局唯一
--      （AC 等无 alpha-3 或数字码的地区留 NULL，不编造）。
--   2. 只落扁平主字段；currencies / languages / borders / tld / area_codes / 旗帜等
--      嵌套或展示数据留在 datasets/countries，不拆子表，避免为未发生的查询建模。
--   3. 经纬度、面积允许 NULL；dial_code / phone_prefix 必填，phone_prefix 以 + 开头。
--   4. 与 geo_division 通过 country = iso2 逻辑关联，不在两边互建外键，避免国家数据更新
--      阻塞区划表；需要国家名时在查询中 JOIN。
--
-- 编码：UTF-8 无 BOM + LF（psql 直传字节，BOM 会被当成语句内容）。
-- 字段口径见文末 COMMENT ON；设计取舍见同目录 README.md。

BEGIN;

CREATE TABLE IF NOT EXISTS countries (
    iso2                CHAR(2)       NOT NULL,
    iso3                CHAR(3)       NULL,
    ccn3                CHAR(3)       NULL,
    name_zh             VARCHAR(64)   NOT NULL,
    name_en             VARCHAR(128)  NOT NULL,
    name_en_official    VARCHAR(128)  NOT NULL DEFAULT '',
    capital             VARCHAR(64)   NOT NULL DEFAULT '',
    region              VARCHAR(32)   NOT NULL DEFAULT '',
    subregion           VARCHAR(64)   NOT NULL DEFAULT '',
    dial_code           VARCHAR(8)    NOT NULL,
    phone_prefix        VARCHAR(8)    NOT NULL,
    lat                 NUMERIC(9,6)  NULL,
    lng                 NUMERIC(9,6)  NULL,
    area                NUMERIC(14,2) NULL,
    flag_file           VARCHAR(32)   NOT NULL DEFAULT '',
    updated_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

    CONSTRAINT countries_pk PRIMARY KEY (iso2),
    CONSTRAINT countries_iso2_ck
        CHECK (iso2 ~ '^[A-Z]{2}$'),
    CONSTRAINT countries_iso3_ck
        CHECK (iso3 IS NULL OR iso3 ~ '^[A-Z]{3}$'),
    CONSTRAINT countries_ccn3_ck
        CHECK (ccn3 IS NULL OR ccn3 ~ '^[0-9]{3}$'),
    CONSTRAINT countries_name_zh_ck
        CHECK (name_zh <> ''),
    CONSTRAINT countries_name_en_ck
        CHECK (name_en <> ''),
    CONSTRAINT countries_dial_code_ck
        CHECK (dial_code <> ''),
    CONSTRAINT countries_phone_prefix_ck
        CHECK (phone_prefix LIKE '+%'),
    CONSTRAINT countries_lat_ck
        CHECK (lat IS NULL OR lat BETWEEN -90 AND 90),
    CONSTRAINT countries_lng_ck
        CHECK (lng IS NULL OR lng BETWEEN -180 AND 180),
    CONSTRAINT countries_area_ck
        CHECK (area IS NULL OR area >= 0)
);

CREATE UNIQUE INDEX IF NOT EXISTS countries_iso3_uk
    ON countries (iso3)
    WHERE iso3 IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS countries_ccn3_uk
    ON countries (ccn3)
    WHERE ccn3 IS NOT NULL;

COMMENT ON TABLE countries IS '国家/地区主数据；一行一个国家/地区，iso2 主键，核心字段来自 datasets/countries';

COMMENT ON COLUMN countries.iso2 IS 'ISO 3166-1 alpha-2，大写两字母，主键';
COMMENT ON COLUMN countries.iso3 IS 'ISO 3166-1 alpha-3；无则为 NULL，非空唯一';
COMMENT ON COLUMN countries.ccn3 IS 'ISO 3166-1 数字码（3 位）；无则为 NULL，非空唯一';
COMMENT ON COLUMN countries.name_zh IS '中文常用名，如「中国」「中国香港」';
COMMENT ON COLUMN countries.name_en IS '英文常用名，如「China」';
COMMENT ON COLUMN countries.name_en_official IS '英文官方全称；无则为空串';
COMMENT ON COLUMN countries.capital IS '首都；无或不确定为空串';
COMMENT ON COLUMN countries.region IS '洲/大区，如 Asia、Europe；无则为空串';
COMMENT ON COLUMN countries.subregion IS '次区域，如 Eastern Asia；无则为空串';
COMMENT ON COLUMN countries.dial_code IS '国际电话区号（不含 +），如 86';
COMMENT ON COLUMN countries.phone_prefix IS '国际电话前缀（含 +），如 +86';
COMMENT ON COLUMN countries.lat IS '纬度（-90～90）；无则为 NULL';
COMMENT ON COLUMN countries.lng IS '经度（-180～180）；无则为 NULL';
COMMENT ON COLUMN countries.area IS '面积（平方公里）；无则为 NULL';
COMMENT ON COLUMN countries.flag_file IS '本地国旗 SVG 相对路径，如 flags/cn.svg';
COMMENT ON COLUMN countries.updated_at IS '更新时间';

COMMIT;
