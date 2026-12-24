-- identity_document：居民身份证表（SQL Server 2016+）
--
-- 对象：
--   dbo.identity_document              居民身份证（一人一行，号码明文存储）
--   dbo.identity_document_access_log   访问审计（只追加，禁止 UPDATE / DELETE）
--
-- 设计要点（正文 DDL 不再逐处注释，看到陌生名字回这里）：
--   1. 只存居民身份证，一人一行，不建 doc_type / subject_id / superseded_by。
--      证件号码明文存 doc_no，写入前由应用规范化：去空格/全角、15 位升 18 位、末位 x→X；
--      CHECK 强制 18 位（前 17 位数字 + 末位数字或 X）；doc_no 使用 Latin1_General_BIN2，
--      避免默认 CI 排序规则放过大小写变体（小写 x 会被 CHECK 拒绝）。
--   2. doc_no 全局唯一。换证直接更新有效期与签发机关（doc_no 本身由触发器禁止修改）；
--      吊销/失效改 status，不为同一号码保留历史行。
--   3. 与 person 等 schema 并列、不建外键，也不存 person 主键；需要关联时在应用层维护。
--   4. birth_place_code 不建外键：号码前 6 位是签发时区划，撤并码（如莱芜 371200）不在
--      geo_division，硬外键会拒真实数据；查询用 LEFT JOIN。
--   5. 明文存储的取舍：库内无加密/哈希/掩码列；账号列权限、磁盘与备份加密、应用层展示脱敏
--      由部署侧负责，见 README「号码怎么存」。
--   6. 审计表不建 doc_id 外键：审计只追加、证件行可按保留期限物理 DELETE，两者互不阻塞。
--      审计禁改禁删用 INSTEAD OF 触发器实现；TRUNCATE 不触发 DML 触发器，靠不授予 ALTER 权限兜底。
--
-- 编码：UTF-8 with BOM + CRLF（sqlcmd -i 按系统 ACP 解码，无 BOM 中文会被静默丢弃）。
-- sqlcmd：表上有过滤索引，建索引与 DML 要求 QUOTED_IDENTIFIER / ANSI_NULLS / ANSI_PADDING /
--   ANSI_WARNINGS / ARITHABORT / CONCAT_NULL_YIELDS_NULL 为 ON、NUMERIC_ROUNDABORT 为 OFF，
--   脚本头部已全部显式打开；手工用 sqlcmd 做 INSERT/UPDATE/DELETE 仍需加 -I。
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

IF OBJECT_ID(N'dbo.identity_document', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.identity_document (
        id                  UNIQUEIDENTIFIER NOT NULL
            CONSTRAINT DF_identity_document_id DEFAULT (NEWID()),
        doc_no              NVARCHAR(18)     COLLATE Latin1_General_BIN2 NOT NULL,
        holder_name         NVARCHAR(64)     NOT NULL,
        gender              CHAR(1)          NOT NULL,
        birth_date          DATE             NOT NULL,
        birth_place_code    CHAR(6)          NOT NULL,
        issuing_authority   NVARCHAR(128)    NOT NULL
            CONSTRAINT DF_identity_document_authority DEFAULT (N''),
        valid_from          DATE             NOT NULL,
        valid_to            DATE             NULL,
        status              NVARCHAR(16)     NOT NULL
            CONSTRAINT DF_identity_document_status DEFAULT (N'active'),
        verification_status NVARCHAR(16)     NOT NULL
            CONSTRAINT DF_identity_document_verify DEFAULT (N'unverified'),
        verified_at         DATETIMEOFFSET   NULL,
        created_at          DATETIMEOFFSET   NOT NULL
            CONSTRAINT DF_identity_document_created_at DEFAULT (SYSUTCDATETIME()),
        updated_at          DATETIMEOFFSET   NOT NULL
            CONSTRAINT DF_identity_document_updated_at DEFAULT (SYSUTCDATETIME()),
        deleted_at          DATETIMEOFFSET   NULL,

        CONSTRAINT PK_identity_document PRIMARY KEY CLUSTERED (id),
        CONSTRAINT UQ_identity_document_doc_no UNIQUE (doc_no),

        CONSTRAINT CK_identity_document_doc_no
            CHECK (doc_no LIKE N'[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9X]'),
        CONSTRAINT CK_identity_document_gender
            CHECK (gender IN ('M', 'F')),
        CONSTRAINT CK_identity_document_place
            CHECK (birth_place_code LIKE N'[0-9][0-9][0-9][0-9][0-9][0-9]'),
        CONSTRAINT CK_identity_document_valid
            CHECK (valid_to IS NULL OR valid_to >= valid_from),
        CONSTRAINT CK_identity_document_status
            CHECK (status IN (N'active', N'expired', N'revoked')),
        CONSTRAINT CK_identity_document_verify
            CHECK (verification_status IN (N'unverified', N'verified', N'failed')),
        CONSTRAINT CK_identity_document_verify_at
            CHECK ((verification_status = N'verified' AND verified_at IS NOT NULL)
                   OR (verification_status IN (N'unverified', N'failed') AND verified_at IS NULL))
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_identity_document_place'
      AND object_id = OBJECT_ID(N'dbo.identity_document')
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_identity_document_place
        ON dbo.identity_document (birth_place_code);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_identity_document_expiry'
      AND object_id = OBJECT_ID(N'dbo.identity_document')
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_identity_document_expiry
        ON dbo.identity_document (valid_to)
        WHERE deleted_at IS NULL AND status = N'active' AND valid_to IS NOT NULL;
END
GO

IF OBJECT_ID(N'dbo.trg_identity_document_forbid_no_change', N'TR') IS NOT NULL
    DROP TRIGGER dbo.trg_identity_document_forbid_no_change;
GO

CREATE TRIGGER dbo.trg_identity_document_forbid_no_change
ON dbo.identity_document
AFTER UPDATE
AS
BEGIN
    SET NOCOUNT ON;

    IF EXISTS (
        SELECT 1
        FROM inserted i
        INNER JOIN deleted d ON d.id = i.id
        WHERE i.doc_no <> d.doc_no
    )
    BEGIN
        ROLLBACK TRANSACTION;
        ;THROW 50001, N'身份证号码不可修改：换证请更新有效期/签发信息', 1;
    END
END
GO

IF OBJECT_ID(N'dbo.identity_document_access_log', N'U') IS NULL
BEGIN
    CREATE TABLE dbo.identity_document_access_log (
        id                  BIGINT           IDENTITY(1, 1) NOT NULL,
        doc_id              UNIQUEIDENTIFIER NOT NULL,
        actor_id            UNIQUEIDENTIFIER NOT NULL,
        action              NVARCHAR(16)     NOT NULL,
        purpose             NVARCHAR(64)     NOT NULL,
        request_id          NVARCHAR(64)     NOT NULL
            CONSTRAINT DF_identity_document_access_log_request DEFAULT (N''),
        created_at          DATETIMEOFFSET   NOT NULL
            CONSTRAINT DF_identity_document_access_log_created_at DEFAULT (SYSUTCDATETIME()),

        CONSTRAINT PK_identity_document_access_log PRIMARY KEY CLUSTERED (id),
        CONSTRAINT CK_identity_document_access_log_action
            CHECK (action IN (N'create', N'view', N'export', N'verify',
                              N'update', N'delete')),
        CONSTRAINT CK_identity_document_access_log_purpose
            CHECK (LEN(LTRIM(RTRIM(purpose))) > 0)
    );
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_identity_document_access_log_doc'
      AND object_id = OBJECT_ID(N'dbo.identity_document_access_log')
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_identity_document_access_log_doc
        ON dbo.identity_document_access_log (doc_id, created_at DESC);
END
GO

IF NOT EXISTS (
    SELECT 1 FROM sys.indexes
    WHERE name = N'IX_identity_document_access_log_actor'
      AND object_id = OBJECT_ID(N'dbo.identity_document_access_log')
)
BEGIN
    CREATE NONCLUSTERED INDEX IX_identity_document_access_log_actor
        ON dbo.identity_document_access_log (actor_id, created_at DESC);
END
GO

IF OBJECT_ID(N'dbo.trg_identity_document_access_log_immutable', N'TR') IS NOT NULL
    DROP TRIGGER dbo.trg_identity_document_access_log_immutable;
GO

CREATE TRIGGER dbo.trg_identity_document_access_log_immutable
ON dbo.identity_document_access_log
INSTEAD OF UPDATE, DELETE
AS
BEGIN
    SET NOCOUNT ON;
    ;THROW 50002, N'访问审计只追加，禁止 UPDATE / DELETE', 1;
END
GO

DECLARE @props TABLE (tbl SYSNAME NOT NULL, col SYSNAME NULL, descr NVARCHAR(500) NOT NULL);
INSERT INTO @props (tbl, col, descr) VALUES
    (N'identity_document', NULL, N'居民身份证表；一人一行，号码 doc_no 明文存储，规范化与展示脱敏由应用负责'),
    (N'identity_document', N'id', N'行标识；不用号码做主键，也供审计表逻辑引用'),
    (N'identity_document', N'doc_no', N'规范化 18 位身份证号码明文；全局唯一，写入后不可改'),
    (N'identity_document', N'holder_name', N'姓名；明文'),
    (N'identity_document', N'gender', N'性别 M / F；与号码第 17 位一致'),
    (N'identity_document', N'birth_date', N'出生日期；与号码第 7-14 位一致'),
    (N'identity_document', N'birth_place_code', N'籍贯区划码（号码前 6 位，GB/T 2260）；可能对应已撤销区划，故不建外键'),
    (N'identity_document', N'issuing_authority', N'签发机关，如「北京市公安局朝阳分局」；换证时更新'),
    (N'identity_document', N'valid_from', N'有效期起；卡面「有效期限」左半；换证时更新'),
    (N'identity_document', N'valid_to', N'有效期止；NULL 表示长期有效；换证时更新'),
    (N'identity_document', N'status', N'active / expired / revoked'),
    (N'identity_document', N'verification_status', N'unverified / verified / failed；为 verified 当且仅当 verified_at 非空'),
    (N'identity_document', N'verified_at', N'最近一次核验通过时间；未通过或失败时必须为 NULL'),
    (N'identity_document', N'created_at', N'创建时间'),
    (N'identity_document', N'updated_at', N'更新时间；由应用显式写入，触发器不代改'),
    (N'identity_document', N'deleted_at', N'软删除时间；有值即对业务不可见'),
    (N'identity_document_access_log', NULL, N'证件访问审计；只追加，禁止 UPDATE / DELETE'),
    (N'identity_document_access_log', N'id', N'日志行标识（自增）'),
    (N'identity_document_access_log', N'doc_id', N'被访问证件行的逻辑 UUID；不建外键，证件行物理清理后审计仍保留'),
    (N'identity_document_access_log', N'actor_id', N'操作人标识（后台账号 / 调用方）'),
    (N'identity_document_access_log', N'action', N'create / view / export / verify / update / delete'),
    (N'identity_document_access_log', N'purpose', N'访问目的，必填非空，对应合规上的「目的限定」'),
    (N'identity_document_access_log', N'request_id', N'请求链路 ID，便于与网关日志对齐'),
    (N'identity_document_access_log', N'created_at', N'访问发生时间');

DECLARE @tbl SYSNAME, @col SYSNAME, @descr NVARCHAR(500);
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT tbl, col, descr FROM @props;
OPEN c;
FETCH NEXT FROM c INTO @tbl, @col, @descr;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF @col IS NULL
    BEGIN
        IF NOT EXISTS (
            SELECT 1 FROM sys.extended_properties
            WHERE major_id = OBJECT_ID(N'dbo.' + @tbl)
              AND minor_id = 0
              AND name = N'MS_Description'
        )
            EXEC sys.sp_addextendedproperty
                @name = N'MS_Description',
                @value = @descr,
                @level0type = N'SCHEMA', @level0name = N'dbo',
                @level1type = N'TABLE',  @level1name = @tbl;
    END
    ELSE
    BEGIN
        IF NOT EXISTS (
            SELECT 1
            FROM sys.extended_properties ep
            INNER JOIN sys.columns sc
                ON sc.object_id = ep.major_id AND sc.column_id = ep.minor_id
            WHERE ep.major_id = OBJECT_ID(N'dbo.' + @tbl)
              AND ep.name = N'MS_Description'
              AND sc.name = @col
        )
            EXEC sys.sp_addextendedproperty
                @name = N'MS_Description',
                @value = @descr,
                @level0type = N'SCHEMA', @level0name = N'dbo',
                @level1type = N'TABLE',  @level1name = @tbl,
                @level2type = N'COLUMN', @level2name = @col;
    END
    FETCH NEXT FROM c INTO @tbl, @col, @descr;
END
CLOSE c;
DEALLOCATE c;
GO

COMMIT TRANSACTION;
GO
