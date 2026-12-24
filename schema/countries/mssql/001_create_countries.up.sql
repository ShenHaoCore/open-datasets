-- countries：国家/地区主数据（SQL Server 2016+）
--
-- 表：dbo.countries（一行一个国家/地区）
--
-- 设计要点（正文 DDL 不再逐处注释，看到陌生名字回这里）：
--   1. 主键 iso2 是 ISO 3166-1 alpha-2；iso3 / ccn3 可空，非空时全局唯一
--      （AC 等无 alpha-3 或数字码的地区留 NULL，不编造）。三个代码列用
--      Latin1_General_BIN2，大小写敏感，与 PG 正则口径对齐。
--   2. 只落扁平主字段；currencies / languages / borders / tld / area_codes / 旗帜等
--      嵌套或展示数据留在 datasets/countries，不拆子表，避免为未发生的查询建模。
--   3. 经纬度、面积允许 NULL；dial_code / phone_prefix 必填，phone_prefix 以 + 开头。
--   4. 与 geo_division 通过 country = iso2 逻辑关联，不在两边互建外键，避免国家数据更新
--      阻塞区划表；需要国家名时在查询中 JOIN。
--
-- 编码：UTF-8 with BOM + CRLF（sqlcmd -i 按系统 ACP 解码，无 BOM 中文会被静默丢弃）。
-- sqlcmd：表上有过滤唯一索引，建索引与 DML 要求 QUOTED_IDENTIFIER / ANSI_NULLS /
--   ANSI_PADDING / ANSI_WARNINGS / ARITHABORT / CONCAT_NULL_YIELDS_NULL 为 ON、
--   NUMERIC_ROUNDABORT 为 OFF，脚本头部已全部显式打开；手工用 sqlcmd 做
--   INSERT/UPDATE/DELETE 仍需加 -I。
-- 字段口径见文末扩展属性；设计取舍见同目录 README.md。

SET QUOTED_IDENTIFIER ON;
SET ANSI_NULLS ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
GO

SET NOCOUNT ON;
SET XACT_ABORT ON;
BEGIN TRANSACTION;

IF OBJECT_ID(N'dbo.countries', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.countries (
        iso2                CHAR(2)          COLLATE Latin1_General_BIN2 NOT NULL,
        iso3                CHAR(3)          COLLATE Latin1_General_BIN2 NULL,
        ccn3                CHAR(3)          COLLATE Latin1_General_BIN2 NULL,
        name_zh             NVARCHAR(64)     NOT NULL,
        name_en             NVARCHAR(128)    NOT NULL,
        name_en_official    NVARCHAR(128)    NOT NULL
            CONSTRAINT DF_countries_name_en_official DEFAULT (N''),
        capital             NVARCHAR(64)     NOT NULL
            CONSTRAINT DF_countries_capital DEFAULT (N''),
        region              NVARCHAR(32)     NOT NULL
            CONSTRAINT DF_countries_region DEFAULT (N''),
        subregion           NVARCHAR(64)     NOT NULL
            CONSTRAINT DF_countries_subregion DEFAULT (N''),
        dial_code           NVARCHAR(8)      NOT NULL,
        phone_prefix        NVARCHAR(8)      NOT NULL,
        lat                 DECIMAL(9,6)     NULL,
        lng                 DECIMAL(9,6)     NULL,
        area                DECIMAL(14,2)    NULL,
        flag_file           NVARCHAR(32)     NOT NULL
            CONSTRAINT DF_countries_flag_file DEFAULT (N''),
        updated_at          DATETIMEOFFSET   NOT NULL
            CONSTRAINT DF_countries_updated_at DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT PK_countries PRIMARY KEY CLUSTERED (iso2),
        CONSTRAINT CK_countries_iso2
            CHECK (iso2 LIKE N'[A-Z][A-Z]'),
        CONSTRAINT CK_countries_iso3
            CHECK (iso3 IS NULL OR iso3 LIKE N'[A-Z][A-Z][A-Z]'),
        CONSTRAINT CK_countries_ccn3
            CHECK (ccn3 IS NULL OR ccn3 LIKE N'[0-9][0-9][0-9]'),
        CONSTRAINT CK_countries_name_zh
            CHECK (name_zh <> N''),
        CONSTRAINT CK_countries_name_en
            CHECK (name_en <> N''),
        CONSTRAINT CK_countries_dial_code
            CHECK (dial_code <> N''),
        CONSTRAINT CK_countries_phone_prefix
            CHECK (phone_prefix LIKE N'+%'),
        CONSTRAINT CK_countries_lat
            CHECK (lat IS NULL OR lat BETWEEN -90 AND 90),
        CONSTRAINT CK_countries_lng
            CHECK (lng IS NULL OR lng BETWEEN -180 AND 180),
        CONSTRAINT CK_countries_area
            CHECK (area IS NULL OR area >= 0)
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UQ_countries_iso3'
      AND object_id = OBJECT_ID(N'dbo.countries')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX UQ_countries_iso3
        ON dbo.countries (iso3)
        WHERE iso3 IS NOT NULL;
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'UQ_countries_ccn3'
      AND object_id = OBJECT_ID(N'dbo.countries')
)
BEGIN
    CREATE UNIQUE NONCLUSTERED INDEX UQ_countries_ccn3
        ON dbo.countries (ccn3)
        WHERE ccn3 IS NOT NULL;
END
GO

IF OBJECT_ID(N'dbo.countries', N'U') IS NOT NULL
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM sys.extended_properties
        WHERE major_id = OBJECT_ID(N'dbo.countries') AND minor_id = 0 AND name = N'MS_Description'
    )
        EXEC sys.sp_addextendedproperty
            @name = N'MS_Description',
            @value = N'国家/地区主数据；一行一个国家/地区，iso2 主键，核心字段来自 datasets/countries',
            @level0type = N'SCHEMA', @level0name = N'dbo',
            @level1type = N'TABLE',  @level1name = N'countries';

    DECLARE @cols TABLE (col SYSNAME NOT NULL, descr NVARCHAR(500) NOT NULL);
    INSERT INTO @cols (col, descr) VALUES
        (N'iso2',             N'ISO 3166-1 alpha-2，大写两字母，主键'),
        (N'iso3',             N'ISO 3166-1 alpha-3；无则为 NULL，非空唯一'),
        (N'ccn3',             N'ISO 3166-1 数字码（3 位）；无则为 NULL，非空唯一'),
        (N'name_zh',          N'中文常用名，如「中国」「中国香港」'),
        (N'name_en',          N'英文常用名，如「China」'),
        (N'name_en_official', N'英文官方全称；无则为空串'),
        (N'capital',          N'首都；无或不确定为空串'),
        (N'region',           N'洲/大区，如 Asia、Europe；无则为空串'),
        (N'subregion',        N'次区域，如 Eastern Asia；无则为空串'),
        (N'dial_code',        N'国际电话区号（不含 +），如 86'),
        (N'phone_prefix',     N'国际电话前缀（含 +），如 +86'),
        (N'lat',              N'纬度（-90～90）；无则为 NULL'),
        (N'lng',              N'经度（-180～180）；无则为 NULL'),
        (N'area',             N'面积（平方公里）；无则为 NULL'),
        (N'flag_file',        N'本地国旗 SVG 相对路径，如 flags/cn.svg'),
        (N'updated_at',       N'更新时间');

    DECLARE @col SYSNAME, @descr NVARCHAR(500);
    DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT col, descr FROM @cols;
    OPEN c;
    FETCH NEXT FROM c INTO @col, @descr;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF NOT EXISTS (
            SELECT 1
            FROM sys.extended_properties ep
            INNER JOIN sys.columns sc
                ON sc.object_id = ep.major_id AND sc.column_id = ep.minor_id
            WHERE ep.major_id = OBJECT_ID(N'dbo.countries')
              AND ep.name = N'MS_Description'
              AND sc.name = @col
        )
            EXEC sys.sp_addextendedproperty
                @name = N'MS_Description',
                @value = @descr,
                @level0type = N'SCHEMA', @level0name = N'dbo',
                @level1type = N'TABLE',  @level1name = N'countries',
                @level2type = N'COLUMN', @level2name = @col;

        FETCH NEXT FROM c INTO @col, @descr;
    END
    CLOSE c;
    DEALLOCATE c;
END
GO

COMMIT TRANSACTION;
GO
