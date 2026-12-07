-- =====================================================================
-- 003_viewer.sql — права пользователя viewer_ro (только просмотр), ТЗ v1.4, п. 6.
--
-- Решение заказчика 26.11.2026: людям нужно открыть базу программой
-- (pgAdmin или DBeaver) и посмотреть данные. Для этого отдельный
-- пользователь viewer_ro: только SELECT, без INSERT/UPDATE/DELETE/DDL.
-- admin и claude_rw для просмотра не используются.
--
-- Сначала под postgres создать роль: db/roles/viewer_ro.sql.
-- Затем ОДИН раз, под admin:
--   psql -U admin -d settlements -f db/migrations/003_viewer.sql
-- Обычно оба шага делает db/apply_003.ps1. Одна транзакция: при ошибке
-- ничего не меняется.
--
-- Новые таблицы и представления в будущих миграциях viewer_ro автоматически
-- НЕ видит: право на чтение выдаётся в миграции явно (так задумано, чтобы
-- новая таблица со служебными данными не открылась сама).
-- =====================================================================

\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

DO $$
BEGIN
  IF current_user <> 'admin' THEN
    RAISE EXCEPTION 'Запускайте миграцию под ролью admin (сейчас: %)', current_user;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '002_rules') THEN
    RAISE EXCEPTION 'Сначала примените 002_rules.sql';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '003_viewer') THEN
    RAISE EXCEPTION 'Миграция 003_viewer уже применена, повторять не нужно';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'viewer_ro') THEN
    RAISE EXCEPTION 'Нет роли viewer_ro: сначала под postgres выполните db/roles/viewer_ro.sql';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_roles
              WHERE rolname = 'viewer_ro'
                AND (rolsuper OR rolcreatedb OR rolcreaterole OR rolreplication OR rolbypassrls)) THEN
    RAISE EXCEPTION 'У роли viewer_ro лишние права: выполните заново db/roles/viewer_ro.sql';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member
              WHERE r.rolname = 'viewer_ro') THEN
    RAISE EXCEPTION 'Роль viewer_ro состоит в других ролях; так быть не должно';
  END IF;
END $$;

-- ---------------------------------------------------------------------
-- 1. Подключение к базе и схеме (без TEMPORARY и CREATE)
-- ---------------------------------------------------------------------
DO $$
BEGIN
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO viewer_ro', current_database());
END $$;
GRANT USAGE ON SCHEMA public TO viewer_ro;

-- ---------------------------------------------------------------------
-- 2. Только чтение: таблицы, журнал, представления, отчёты
-- Паролей и токенов в базе нет (они только в .env на ноутбуке).
-- ---------------------------------------------------------------------
GRANT SELECT ON suppliers, invoices, payments, settings, rules,
                change_log, schema_migrations TO viewer_ro;
GRANT SELECT ON v_invoices, v_supplier_balance, v_voided_old, v_rules TO viewer_ro;

-- Отчёты-функции (SQL, только чтение): что оплатить, карточка, день, сверка
GRANT EXECUTE ON FUNCTION fn_next_pay_day(date), v_to_pay(date), v_supplier_card(int),
                          v_day_data(date), fn_reconciliation(int, date, date) TO viewer_ro;

-- ---------------------------------------------------------------------
-- 3. Проверка: viewer_ro может только читать
-- ---------------------------------------------------------------------
DO $$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY['suppliers','invoices','payments','settings','rules',
                           'change_log','schema_migrations'] LOOP
    IF has_table_privilege('viewer_ro', t, 'INSERT') OR has_table_privilege('viewer_ro', t, 'UPDATE')
       OR has_table_privilege('viewer_ro', t, 'DELETE') OR has_table_privilege('viewer_ro', t, 'TRUNCATE') THEN
      RAISE EXCEPTION 'viewer_ro может менять таблицу %; так быть не должно', t;
    END IF;
    IF NOT has_table_privilege('viewer_ro', t, 'SELECT') THEN
      RAISE EXCEPTION 'viewer_ro не может читать таблицу %', t;
    END IF;
  END LOOP;
  IF has_function_privilege('viewer_ro', 'fn_purge_voided(int[])', 'EXECUTE') THEN
    RAISE EXCEPTION 'viewer_ro может вызвать fn_purge_voided; так быть не должно';
  END IF;
  IF has_database_privilege('viewer_ro', current_database(), 'CREATE')
     OR has_database_privilege('viewer_ro', current_database(), 'TEMPORARY')
     OR has_schema_privilege('viewer_ro', 'public', 'CREATE') THEN
    RAISE EXCEPTION 'viewer_ro может создавать объекты; так быть не должно';
  END IF;
END $$;

INSERT INTO schema_migrations (version) VALUES ('003_viewer');

COMMIT;
