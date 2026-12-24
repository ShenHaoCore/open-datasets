-- identity_document 回滚（SQL Server）：先删审计表，再删主表；触发器随表删除
IF OBJECT_ID(N'dbo.identity_document_access_log', N'U') IS NOT NULL
BEGIN
    DROP TABLE dbo.identity_document_access_log;
END
GO

IF OBJECT_ID(N'dbo.identity_document', N'U') IS NOT NULL
BEGIN
    DROP TABLE dbo.identity_document;
END
GO
