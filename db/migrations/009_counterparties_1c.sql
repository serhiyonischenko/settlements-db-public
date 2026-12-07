-- =====================================================================
-- 009_counterparties_1c.sql — справочник контрагентов 1С (ТЗ v1.13, п. 3).
--
-- Решение заказчика 01.12.2026: полный список контрагентов из 1С хранится
-- в базе, чтобы в файле загрузки проплат (РКО) и других файлах для 1С
-- название контрагента точно совпадало с 1С.
--
-- Что делает:
--   1. таблица counterparties_1c: name — название ДОСЛОВНО как в 1С
--      (регистр, «бывш», пометки не исправлять), note — пояснение,
--      supplier_id — к какому поставщику базы относится (может быть пусто;
--      у поставщика не больше одного действующего контрагента 1С),
--      active — есть ли сейчас в 1С (ненужное не удалять: active = false);
--   2. представление v_counterparties_1c (контрагент + поставщик базы);
--   3. список из 1С от заказчика 01.12.2026 (135 строк, дословно);
--   4. права: claude_rw — SELECT/INSERT/UPDATE (без DELETE), viewer_ro —
--      только SELECT. Изменения пишутся в журнал (change_log).
-- Привязка к поставщикам и правило — db/seed/016_counterparties_1c_seed.sql.
-- suppliers.name / name_1c НЕ меняются.
--
-- Запускать ОДИН раз под admin (обычно через db/apply_counterparties.ps1):
--   psql -U admin -d settlements -f db/migrations/009_counterparties_1c.sql
-- Одна транзакция: при ошибке ничего не меняется.
-- =====================================================================
\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

DO $$
BEGIN
  IF current_user <> 'admin' THEN
    RAISE EXCEPTION 'Запускайте миграцию под ролью admin (сейчас: %)', current_user;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '008_split_returns') THEN
    RAISE EXCEPTION 'Сначала примените 008_split_returns (db/apply_split_returns.ps1)';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '009_counterparties_1c') THEN
    RAISE EXCEPTION 'Миграция 009_counterparties_1c уже применена, повторять не нужно';
  END IF;
END $$;

SET LOCAL app.change_note = 'миграция 009_counterparties_1c: список контрагентов 1С (решение заказчика 01.12.2026)';

-- ---------------------------------------------------------------------
-- 1. Таблица
-- ---------------------------------------------------------------------
CREATE TABLE counterparties_1c (
  id          serial PRIMARY KEY,
  name        text NOT NULL UNIQUE,            -- дословно как в справочнике контрагентов 1С
  supplier_id integer REFERENCES suppliers(id), -- поставщик базы (пусто — не привязан)
  note        text,                            -- пояснение (пометки в названии, служебные записи)
  active      boolean NOT NULL DEFAULT true,   -- есть в 1С сейчас; ненужное — false, не удалять
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT counterparties_1c_name_not_blank CHECK (btrim(name) <> '' AND name = btrim(name))
);
COMMENT ON TABLE counterparties_1c IS
  'Справочник контрагентов 1С (дословно). Название для файлов в 1С (РКО): по supplier_id; правило «Названия контрагентов 1С»';

-- У поставщика не больше одного действующего контрагента 1С.
CREATE UNIQUE INDEX counterparties_1c_supplier_uq ON counterparties_1c (supplier_id)
  WHERE supplier_id IS NOT NULL AND active;
CREATE INDEX counterparties_1c_lower_idx ON counterparties_1c (lower(name));

CREATE TRIGGER counterparties_1c_change_log AFTER UPDATE OR DELETE ON counterparties_1c
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();

-- ---------------------------------------------------------------------
-- 2. Представление
-- ---------------------------------------------------------------------
CREATE VIEW v_counterparties_1c AS
SELECT c.id, c.name, c.active, c.note, c.supplier_id,
       s.name AS supplier_name, s.name_1c AS supplier_name_1c
  FROM counterparties_1c c
  LEFT JOIN suppliers s ON s.id = c.supplier_id
 ORDER BY lower(c.name);

-- ---------------------------------------------------------------------
-- 3. Demo list of 1C counterparties (the real list is not published)
-- ---------------------------------------------------------------------
INSERT INTO counterparties_1c (name, note) VALUES
  ('Demo Supplier A LLC', NULL),
  ('Demo Supplier B LLC', NULL),
  ('Demo Bakery C LLC', NULL),
  ('Demo Dairy D LLC', NULL),
  ('Demo Sole Trader E', NULL);

-- ---------------------------------------------------------------------
-- 4. Права
-- ---------------------------------------------------------------------
REVOKE ALL ON counterparties_1c, v_counterparties_1c FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON counterparties_1c TO claude_rw;
GRANT USAGE, SELECT ON SEQUENCE counterparties_1c_id_seq TO claude_rw;
GRANT SELECT ON v_counterparties_1c TO claude_rw;
GRANT SELECT ON counterparties_1c, v_counterparties_1c TO viewer_ro;

DO $$
BEGIN
  IF (SELECT count(*) FROM counterparties_1c) <> 5 THEN
    RAISE EXCEPTION 'Expected 5 demo 1C counterparties, загружено %', (SELECT count(*) FROM counterparties_1c);
  END IF;
  IF has_table_privilege('claude_rw', 'counterparties_1c', 'DELETE')
     OR has_table_privilege('claude_rw', 'counterparties_1c', 'TRUNCATE') THEN
    RAISE EXCEPTION 'claude_rw может удалять из counterparties_1c; так быть не должно';
  END IF;
  IF has_table_privilege('viewer_ro', 'counterparties_1c', 'INSERT')
     OR has_table_privilege('viewer_ro', 'counterparties_1c', 'UPDATE')
     OR has_table_privilege('viewer_ro', 'counterparties_1c', 'DELETE') THEN
    RAISE EXCEPTION 'viewer_ro может менять counterparties_1c; так быть не должно';
  END IF;
  IF NOT has_table_privilege('viewer_ro', 'v_counterparties_1c', 'SELECT')
     OR NOT has_table_privilege('claude_rw', 'v_counterparties_1c', 'SELECT') THEN
    RAISE EXCEPTION 'нет права SELECT на v_counterparties_1c';
  END IF;
END $$;

INSERT INTO schema_migrations (version) VALUES ('009_counterparties_1c');

COMMIT;
