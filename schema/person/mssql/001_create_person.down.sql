-- 回滚 person 域：先删视图，再删子表，最后删主表（外键依赖顺序）

SET QUOTED_IDENTIFIER ON;
GO

IF OBJECT_ID(N'dbo.person_primary_contact', N'V') IS NOT NULL
    DROP VIEW dbo.person_primary_contact;
GO

IF OBJECT_ID(N'dbo.person_current_measurement', N'V') IS NOT NULL
    DROP VIEW dbo.person_current_measurement;
GO

IF OBJECT_ID(N'dbo.person_contact', N'U') IS NOT NULL
    DROP TABLE dbo.person_contact;
GO

IF OBJECT_ID(N'dbo.person_measurement', N'U') IS NOT NULL
    DROP TABLE dbo.person_measurement;
GO

IF OBJECT_ID(N'dbo.person', N'U') IS NOT NULL
    DROP TABLE dbo.person;
GO
