-- identity_document：居民身份证表（PostgreSQL 13+，gen_random_uuid 为内置函数）
--
-- 对象：
--   identity_document              居民身份证（一人一行，号码明文存储）
--   identity_document_access_log   访问审计（只追加，数据库侧禁止 UPDATE / DELETE / TRUNCATE）
--
-- 设计要点（正文 DDL 不再逐处注释，看到陌生名字回这里）：
--   1. 只存居民身份证，一人一行，不建 doc_type / subject_id / superseded_by。
--      证件号码明文存 doc_no，写入前由应用规范化：去空格/全角、15 位升 18 位、末位 x→X；
--      CHECK 强制 18 位（前 17 位数字 + 末位数字或 X）。
--   2. doc_no 全局唯一。换证直接更新有效期与签发机关（doc_no 本身由触发器禁止修改）；
--      吊销/失效改 status，不为同一号码保留历史行。
--   3. 与 person 等 schema 并列、不建外键，也不存 person 主键；需要关联时在应用层维护。
--   4. birth_place_code 不建外键：号码前 6 位是签发时区划，撤并码（如莱芜 371200）不在
--      geo_division，硬外键会拒真实数据；查询用 LEFT JOIN。
--   5. 明文存储的取舍：库内无加密/哈希/掩码列；账号列权限、磁盘与备份加密、应用层展示脱敏
--      由部署侧负责，见 README「号码怎么存」。
--   6. 审计表不建 doc_id 外键：审计只追加、证件行可按保留期限物理 DELETE，两者互不阻塞。
--
-- 编码：UTF-8 无 BOM + LF（psql 直传字节，BOM 会被当成语句内容）。
-- 字段口径见文末 COMMENT ON；设计取舍见同目录 README.md。

BEGIN;

CREATE TABLE IF NOT EXISTS identity_document (
    id                  UUID          NOT NULL DEFAULT gen_random_uuid(),
    doc_no              VARCHAR(18)   NOT NULL,
    holder_name         VARCHAR(64)   NOT NULL,
    gender              CHAR(1)       NOT NULL,
    birth_date          DATE          NOT NULL,
    birth_place_code    CHAR(6)       NOT NULL,
    issuing_authority   VARCHAR(128)  NOT NULL DEFAULT '',
    valid_from          DATE          NOT NULL,
    valid_to            DATE          NULL,
    status              VARCHAR(16)   NOT NULL DEFAULT 'active',
    verification_status VARCHAR(16)   NOT NULL DEFAULT 'unverified',
    verified_at         TIMESTAMPTZ   NULL,
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    updated_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),
    deleted_at          TIMESTAMPTZ   NULL,

    CONSTRAINT identity_document_pk PRIMARY KEY (id),
    CONSTRAINT identity_document_doc_no_uk UNIQUE (doc_no),

    CONSTRAINT identity_document_doc_no_ck
        CHECK (doc_no ~ '^[0-9]{17}[0-9X]$'),
    CONSTRAINT identity_document_gender_ck
        CHECK (gender IN ('M', 'F')),
    CONSTRAINT identity_document_place_ck
        CHECK (birth_place_code ~ '^[0-9]{6}$'),
    CONSTRAINT identity_document_valid_ck
        CHECK (valid_to IS NULL OR valid_to >= valid_from),
    CONSTRAINT identity_document_status_ck
        CHECK (status IN ('active', 'expired', 'revoked')),
    CONSTRAINT identity_document_verify_ck
        CHECK (verification_status IN ('unverified', 'verified', 'failed')),
    CONSTRAINT identity_document_verify_at_ck
        CHECK ((verification_status = 'verified') = (verified_at IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS identity_document_place_idx
    ON identity_document (birth_place_code);

CREATE INDEX IF NOT EXISTS identity_document_expiry_idx
    ON identity_document (valid_to)
    WHERE deleted_at IS NULL AND status = 'active' AND valid_to IS NOT NULL;

COMMENT ON TABLE identity_document IS '居民身份证表；一人一行，号码 doc_no 明文存储，规范化与展示脱敏由应用负责';

COMMENT ON COLUMN identity_document.id IS '行标识；不用号码做主键，也供审计表逻辑引用';
COMMENT ON COLUMN identity_document.doc_no IS '规范化 18 位身份证号码明文；全局唯一，写入后不可改';
COMMENT ON COLUMN identity_document.holder_name IS '姓名；明文';
COMMENT ON COLUMN identity_document.gender IS '性别 M / F；与号码第 17 位一致';
COMMENT ON COLUMN identity_document.birth_date IS '出生日期；与号码第 7-14 位一致';
COMMENT ON COLUMN identity_document.birth_place_code IS '籍贯区划码（号码前 6 位，GB/T 2260）；可能对应已撤销区划，故不建外键';
COMMENT ON COLUMN identity_document.issuing_authority IS '签发机关，如「北京市公安局朝阳分局」；换证时更新';
COMMENT ON COLUMN identity_document.valid_from IS '有效期起；卡面「有效期限」左半；换证时更新';
COMMENT ON COLUMN identity_document.valid_to IS '有效期止；NULL 表示长期有效；换证时更新';
COMMENT ON COLUMN identity_document.status IS 'active / expired / revoked';
COMMENT ON COLUMN identity_document.verification_status IS 'unverified / verified / failed；为 verified 当且仅当 verified_at 非空';
COMMENT ON COLUMN identity_document.verified_at IS '最近一次核验通过时间；未通过或失败时必须为 NULL';
COMMENT ON COLUMN identity_document.created_at IS '创建时间';
COMMENT ON COLUMN identity_document.updated_at IS '更新时间；由应用显式写入，触发器不代改';
COMMENT ON COLUMN identity_document.deleted_at IS '软删除时间；有值即对业务不可见';

CREATE OR REPLACE FUNCTION identity_document_forbid_no_change() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.doc_no IS DISTINCT FROM OLD.doc_no THEN
        RAISE EXCEPTION '身份证号码不可修改（id=%）：换证请更新有效期/签发信息', OLD.id
            USING ERRCODE = '23514';
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS identity_document_forbid_no_change_trg ON identity_document;
CREATE TRIGGER identity_document_forbid_no_change_trg
    BEFORE UPDATE ON identity_document
    FOR EACH ROW EXECUTE FUNCTION identity_document_forbid_no_change();

CREATE TABLE IF NOT EXISTS identity_document_access_log (
    id                  BIGINT        GENERATED ALWAYS AS IDENTITY,
    doc_id              UUID          NOT NULL,
    actor_id            UUID          NOT NULL,
    action              VARCHAR(16)   NOT NULL,
    purpose             VARCHAR(64)   NOT NULL,
    request_id          VARCHAR(64)   NOT NULL DEFAULT '',
    created_at          TIMESTAMPTZ   NOT NULL DEFAULT NOW(),

    CONSTRAINT identity_document_access_log_pk PRIMARY KEY (id),
    CONSTRAINT identity_document_access_log_action_ck
        CHECK (action IN ('create', 'view', 'export', 'verify', 'update', 'delete')),
    CONSTRAINT identity_document_access_log_purpose_ck
        CHECK (length(btrim(purpose)) > 0)
);

CREATE INDEX IF NOT EXISTS identity_document_access_log_doc_idx
    ON identity_document_access_log (doc_id, created_at DESC);

CREATE INDEX IF NOT EXISTS identity_document_access_log_actor_idx
    ON identity_document_access_log (actor_id, created_at DESC);

COMMENT ON TABLE identity_document_access_log IS '证件访问审计；只追加，数据库侧禁止 UPDATE / DELETE / TRUNCATE';
COMMENT ON COLUMN identity_document_access_log.id IS '日志行标识（自增）';
COMMENT ON COLUMN identity_document_access_log.doc_id IS '被访问证件行的逻辑 UUID；不建外键，证件行物理清理后审计仍保留';
COMMENT ON COLUMN identity_document_access_log.actor_id IS '操作人标识（后台账号 / 调用方）';
COMMENT ON COLUMN identity_document_access_log.action IS 'create / view / export / verify / update / delete';
COMMENT ON COLUMN identity_document_access_log.purpose IS '访问目的，必填非空，对应合规上的「目的限定」';
COMMENT ON COLUMN identity_document_access_log.request_id IS '请求链路 ID，便于与网关日志对齐';
COMMENT ON COLUMN identity_document_access_log.created_at IS '访问发生时间';

CREATE OR REPLACE FUNCTION identity_document_access_log_immutable() RETURNS TRIGGER
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '访问审计只追加，禁止 %', TG_OP
        USING ERRCODE = '23514';
END;
$$;

DROP TRIGGER IF EXISTS identity_document_access_log_no_mutate_trg ON identity_document_access_log;
CREATE TRIGGER identity_document_access_log_no_mutate_trg
    BEFORE UPDATE OR DELETE ON identity_document_access_log
    FOR EACH ROW EXECUTE FUNCTION identity_document_access_log_immutable();

DROP TRIGGER IF EXISTS identity_document_access_log_no_truncate_trg ON identity_document_access_log;
CREATE TRIGGER identity_document_access_log_no_truncate_trg
    BEFORE TRUNCATE ON identity_document_access_log
    FOR EACH STATEMENT EXECUTE FUNCTION identity_document_access_log_immutable();

COMMIT;
