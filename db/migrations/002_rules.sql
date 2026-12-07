-- =====================================================================
-- 002_rules.sql — таблица правил работы Claude (ТЗ v1.3, п. 3 «rules», п. 5)
--
-- Решение заказчика 25.11.2026: все правила работы (обработка накладных,
-- правила по поставщикам и магазинам, общие правила) хранятся в базе.
-- Claude читает их перед работой (v_rules) и записывает новые в rules.
--
-- Запускать ОДИН раз, под ролью admin, после 001_init.sql:
--   psql -U admin -d settlements -f db/migrations/002_rules.sql
-- Правила из ТЗ загружает db/seed/002_rules_seed.sql (после этой миграции).
-- Вся миграция — одна транзакция: при ошибке ничего не меняется.
-- =====================================================================

\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

DO $$
BEGIN
  IF current_user <> 'admin' THEN
    RAISE EXCEPTION 'Запускайте миграцию под ролью admin (сейчас: %)', current_user;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '001_init') THEN
    RAISE EXCEPTION 'Сначала примените 001_init.sql';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '002_rules') THEN
    RAISE EXCEPTION 'Миграция 002_rules уже применена, повторять не нужно';
  END IF;
END $$;

-- ---------------------------------------------------------------------
-- 1. Таблица правил
-- Правило не удаляется: ненужное выключается (active = false), старый текст
-- остаётся в change_log. locked = true — правило безопасности: его меняет
-- только admin (владелец), claude_rw может лишь читать.
-- ---------------------------------------------------------------------
CREATE TABLE rules (
  id          serial PRIMARY KEY,
  scope       text NOT NULL CHECK (scope IN ('общее','поставщик','магазин')),
  supplier_id int REFERENCES suppliers,      -- только для scope = 'поставщик'
  shop        text CHECK (shop IN ('м1','м2')),  -- только для scope = 'магазин'
  category    text NOT NULL,                 -- накладные, платежи, оплата, Приват24, безопасность, … (список в INSTRUCTION.md)
  title       text NOT NULL,                 -- коротко, о чём правило
  body        text NOT NULL,                 -- текст правила
  source      text,                          -- откуда: «ТЗ п. 4», «решение заказчика 19.11.2026», …
  author      text,                          -- кто установил: Owner, Dev, ТЗ
  active      boolean NOT NULL DEFAULT true,
  locked      boolean NOT NULL DEFAULT false,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  created_by  text NOT NULL DEFAULT session_user,
  CONSTRAINT rules_scope_target CHECK (
       (scope = 'общее'     AND supplier_id IS NULL     AND shop IS NULL)
    OR (scope = 'поставщик' AND supplier_id IS NOT NULL AND shop IS NULL)
    OR (scope = 'магазин'   AND supplier_id IS NULL     AND shop IS NOT NULL)),
  CONSTRAINT rules_text_not_empty CHECK (
    btrim(category) <> '' AND btrim(title) <> '' AND btrim(body) <> '')
);

-- Одно активное правило с таким заголовком на поставщика / магазин / общее
CREATE UNIQUE INDEX rules_active_title_uq
  ON rules (scope, coalesce(supplier_id, 0), coalesce(shop, ''), lower(btrim(title)))
  WHERE active;
CREATE INDEX rules_supplier_idx ON rules (supplier_id);

-- Дата изменения ставится сама; правила безопасности (locked) меняет только admin
CREATE FUNCTION fn_rules_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.created_at := now();
    NEW.updated_at := now();
    NEW.created_by := session_user;
    RETURN NEW;
  END IF;
  IF OLD.locked AND NOT pg_has_role(current_user, 'admin', 'MEMBER') THEN
    RAISE EXCEPTION 'Правило % защищено (правило безопасности): менять его может только владелец под admin', OLD.id;
  END IF;
  NEW.created_at := OLD.created_at;
  NEW.created_by := OLD.created_by;
  IF to_jsonb(NEW) - 'updated_at' IS DISTINCT FROM to_jsonb(OLD) - 'updated_at' THEN
    NEW.updated_at := now();
  ELSE
    NEW.updated_at := OLD.updated_at;
  END IF;
  RETURN NEW;
END $$;

REVOKE ALL ON FUNCTION fn_rules_guard() FROM PUBLIC;

CREATE TRIGGER rules_guard BEFORE INSERT OR UPDATE ON rules
  FOR EACH ROW EXECUTE FUNCTION fn_rules_guard();

-- Журнал: как у остальных таблиц (001_init, fn_change_log) — UPDATE и DELETE
CREATE TRIGGER rules_change_log AFTER UPDATE OR DELETE ON rules
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();

-- ---------------------------------------------------------------------
-- 2. Представление: активные правила, сначала общие, потом магазины,
-- потом поставщики. Claude читает его перед работой.
-- ---------------------------------------------------------------------
CREATE VIEW v_rules AS
SELECT r.id,
       r.scope,
       r.category,
       r.supplier_id,
       s.short_name AS supplier,
       r.shop,
       r.title,
       r.body,
       r.locked,
       r.source,
       r.author,
       r.updated_at
  FROM rules r
  LEFT JOIN suppliers s ON s.id = r.supplier_id
 WHERE r.active
 ORDER BY CASE r.scope WHEN 'общее' THEN 1 WHEN 'магазин' THEN 2 ELSE 3 END,
          s.short_name NULLS FIRST, r.shop NULLS FIRST, r.id;

-- ---------------------------------------------------------------------
-- 3. Права (ТЗ п. 6)
-- claude_rw: читать всё; добавлять и менять правила только в рабочих
-- колонках. locked, даты и автора записи claude_rw не задаёт.
-- DELETE/TRUNCATE нет: ненужное правило выключается (active = false).
-- ---------------------------------------------------------------------
REVOKE ALL ON rules, v_rules FROM PUBLIC;
GRANT SELECT ON rules, v_rules TO claude_rw;
GRANT INSERT (scope, supplier_id, shop, category, title, body, source, author, active)
   ON rules TO claude_rw;
GRANT UPDATE (scope, supplier_id, shop, category, title, body, source, author, active)
   ON rules TO claude_rw;
GRANT USAGE, SELECT ON SEQUENCE rules_id_seq TO claude_rw;

INSERT INTO schema_migrations (version) VALUES ('002_rules');

COMMIT;
