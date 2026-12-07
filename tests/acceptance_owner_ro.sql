-- =====================================================================
-- acceptance_owner_ro.sql — приёмка пользователя owner_ro (ТЗ v1.20, п. 6).
-- Запуск под postgres (нужен SET ROLE): обычно из db/apply_owner.ps1.
--   psql -U postgres -d settlements -f tests/acceptance_owner_ro.sql
-- Ничего не меняет: всё в транзакции с ROLLBACK. Ошибка = приёмка не пройдена.
-- =====================================================================

\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

-- 1. Атрибуты и настройки роли
DO $$
DECLARE r record;
BEGIN
  SELECT * INTO r FROM pg_roles WHERE rolname = 'owner_ro';
  IF NOT FOUND THEN RAISE EXCEPTION 'нет роли owner_ro'; END IF;
  IF r.rolsuper OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication OR r.rolbypassrls THEN
    RAISE EXCEPTION 'у owner_ro лишние права';
  END IF;
  IF NOT ('default_transaction_read_only=on' = ANY (coalesce(r.rolconfig, '{}'))) THEN
    RAISE EXCEPTION 'у owner_ro не включено default_transaction_read_only';
  END IF;
  IF r.rolpassword IS NULL AND NOT r.rolcanlogin THEN
    RAISE NOTICE 'owner_ro отключена (NOLOGIN)';
  END IF;
END $$;

-- 2. Права по каталогу: всё читать, ничего не менять
DO $$
DECLARE t record; f record; n int := 0;
BEGIN
  FOR t IN SELECT c.oid, c.relname, c.relkind FROM pg_class c
            JOIN pg_namespace s ON s.oid = c.relnamespace
           WHERE s.nspname = 'public' AND c.relkind IN ('r','v','m','S') LOOP
    IF t.relkind = 'S' THEN
      IF has_sequence_privilege('owner_ro', t.oid, 'USAGE') OR has_sequence_privilege('owner_ro', t.oid, 'UPDATE') THEN
        RAISE EXCEPTION 'owner_ro может двигать счётчик %', t.relname;
      END IF;
      CONTINUE;
    END IF;
    IF NOT has_table_privilege('owner_ro', t.oid, 'SELECT') THEN
      RAISE EXCEPTION 'owner_ro не может читать %', t.relname;
    END IF;
    IF has_table_privilege('owner_ro', t.oid, 'INSERT') OR has_table_privilege('owner_ro', t.oid, 'UPDATE')
       OR has_table_privilege('owner_ro', t.oid, 'DELETE') OR has_table_privilege('owner_ro', t.oid, 'TRUNCATE')
       OR has_table_privilege('owner_ro', t.oid, 'TRIGGER') OR has_table_privilege('owner_ro', t.oid, 'REFERENCES') THEN
      RAISE EXCEPTION 'owner_ro может менять %', t.relname;
    END IF;
    IF has_any_column_privilege('owner_ro', t.oid, 'INSERT') OR has_any_column_privilege('owner_ro', t.oid, 'UPDATE') THEN
      RAISE EXCEPTION 'owner_ro может менять колонки %', t.relname;
    END IF;
    n := n + 1;
  END LOOP;
  RAISE NOTICE 'таблиц и представлений для чтения: %', n;

  -- Отчётные функции: доступны и только читают (не VOLATILE)
  FOR f IN SELECT p.oid, p.oid::regprocedure AS sig, p.provolatile, p.prosecdef
             FROM pg_proc p JOIN pg_namespace s ON s.oid = p.pronamespace
            WHERE s.nspname = 'public' AND p.prorettype <> 'trigger'::regtype LOOP
    IF f.sig::text = 'fn_purge_voided(integer[])' THEN
      IF has_function_privilege('owner_ro', f.oid, 'EXECUTE') THEN
        RAISE EXCEPTION 'owner_ro может вызвать fn_purge_voided';
      END IF;
    ELSIF has_function_privilege('owner_ro', f.oid, 'EXECUTE') AND (f.provolatile = 'v' OR f.prosecdef) THEN
      RAISE EXCEPTION 'owner_ro доступна функция %, которая может писать', f.sig;
    END IF;
  END LOOP;
  IF NOT has_function_privilege('owner_ro', 'fn_payment_split(date)', 'EXECUTE')
     OR NOT has_function_privilege('owner_ro', 'fn_payment_audit(date)', 'EXECUTE')
     OR NOT has_function_privilege('owner_ro', 'v_to_pay(date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'owner_ro не может вызвать функции платёжек';
  END IF;

  -- членство только в viewer_ro, без SET ROLE и без права раздавать
  IF EXISTS (SELECT 1 FROM pg_auth_members m JOIN pg_roles r ON r.oid = m.member
              JOIN pg_roles g ON g.oid = m.roleid
             WHERE r.rolname = 'owner_ro'
               AND (g.rolname <> 'viewer_ro' OR m.set_option OR m.admin_option OR NOT m.inherit_option)) THEN
    RAISE EXCEPTION 'у owner_ro лишнее членство в ролях (или SET/ADMIN)';
  END IF;

  IF has_database_privilege('owner_ro', current_database(), 'CREATE')
     OR has_database_privilege('owner_ro', current_database(), 'TEMPORARY')
     OR has_schema_privilege('owner_ro', 'public', 'CREATE') THEN
    RAISE EXCEPTION 'owner_ro может создавать объекты';
  END IF;
END $$;

-- 3. Живая проба под owner_ro: чтение проходит, запись отклоняется
SET LOCAL ROLE owner_ro;
DO $$
DECLARE n numeric; ok boolean;
BEGIN
  SELECT count(*) INTO n FROM v_invoices;
  SELECT count(*) INTO n FROM v_rules;
  SELECT count(*) INTO n FROM fn_payment_split(fn_next_pay_day(current_date));
  SELECT count(*) INTO n FROM fn_payment_audit(fn_next_pay_day(current_date));
  SELECT count(*) INTO n FROM v_to_pay(fn_next_pay_day(current_date));

  ok := false;
  BEGIN UPDATE settings SET value = value WHERE false;
  EXCEPTION WHEN insufficient_privilege OR read_only_sql_transaction THEN ok := true; END;
  IF NOT ok THEN RAISE EXCEPTION 'owner_ro смогла выполнить UPDATE settings'; END IF;

  ok := false;
  BEGIN INSERT INTO payments (supplier_id) VALUES (NULL);
  EXCEPTION WHEN insufficient_privilege OR read_only_sql_transaction THEN ok := true; END;
  IF NOT ok THEN RAISE EXCEPTION 'owner_ro смогла выполнить INSERT payments'; END IF;

  ok := false;
  BEGIN UPDATE rules SET body = body WHERE false;
  EXCEPTION WHEN insufficient_privilege OR read_only_sql_transaction THEN ok := true; END;
  IF NOT ok THEN RAISE EXCEPTION 'owner_ro смогла выполнить UPDATE rules'; END IF;

  ok := false;
  BEGIN DELETE FROM invoices WHERE false;
  EXCEPTION WHEN insufficient_privilege OR read_only_sql_transaction THEN ok := true; END;
  IF NOT ok THEN RAISE EXCEPTION 'owner_ro смогла выполнить DELETE invoices'; END IF;

  ok := false;
  BEGIN EXECUTE 'CREATE TABLE owner_probe (x int)';
  EXCEPTION WHEN insufficient_privilege OR read_only_sql_transaction THEN ok := true; END;
  IF NOT ok THEN RAISE EXCEPTION 'owner_ro смогла создать таблицу'; END IF;

  RAISE NOTICE 'OWNER_RO OK: читает всё, отчёты и платёжки работают, запись отклонена';
END $$;
RESET ROLE;

ROLLBACK;
