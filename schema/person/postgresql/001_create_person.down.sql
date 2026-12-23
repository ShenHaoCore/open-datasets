-- 回滚 person 域：先删视图，再删子表，最后删主表（外键依赖顺序）

BEGIN;

DROP VIEW IF EXISTS person_primary_contact;
DROP VIEW IF EXISTS person_current_measurement;
DROP TABLE IF EXISTS person_contact;
DROP TABLE IF EXISTS person_measurement;
DROP TABLE IF EXISTS person;

COMMIT;
