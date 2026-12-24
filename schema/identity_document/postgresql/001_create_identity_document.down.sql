-- identity_document 回滚（PostgreSQL）：先删审计表，再删主表，最后删触发器函数
DROP TABLE IF EXISTS identity_document_access_log;
DROP TABLE IF EXISTS identity_document;

DROP FUNCTION IF EXISTS identity_document_access_log_immutable();
DROP FUNCTION IF EXISTS identity_document_forbid_no_change();
