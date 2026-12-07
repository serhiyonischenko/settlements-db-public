-- =====================================================================
-- 004_taxes.sql — отдельный учёт оплат налогов (ТЗ v1.7, п. 3).
--
-- Решение заказчика 27.11.2026: налоги (ПДВ, ЄП, ЄСВ, ПДФО, військовий
-- збір и т.п.) ведутся отдельно от поставщиков и в долги поставщиков
-- не попадают. Номер платёжки (nd) берётся из общего счётчика
-- settings.privat_last_nd — тот же, что у платёжек поставщикам.
--
-- Что делает:
--   1. таблица tax_payments (журнал изменений, без DELETE для claude_rw);
--   2. представление v_tax_payments (строки) и v_tax_summary (итоги
--      по месяцу и виду налога);
--   3. права: claude_rw — SELECT/INSERT/UPDATE, viewer_ro — только SELECT;
-- Правила категории «налоги» — отдельно, db/seed/008_rules_taxes_seed.sql.
--
-- Запускать ОДИН раз под admin (обычно через db/apply_taxes.ps1):
--   psql -U admin -d settlements -f db/migrations/004_taxes.sql
--   psql -U admin -d settlements -f db/seed/008_rules_taxes_seed.sql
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
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '003_viewer') THEN
    RAISE EXCEPTION 'Сначала примените 003_viewer (db/apply_003.ps1)';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '004_taxes') THEN
    RAISE EXCEPTION 'Миграция 004_taxes уже применена, повторять не нужно';
  END IF;
END $$;

SET LOCAL app.change_note = 'миграция 004_taxes: учёт оплат налогов (решение заказчика 27.11.2026)';

-- ---------------------------------------------------------------------
-- 1. Таблица оплат налогов
-- Суммы положительные. Ошибочную строку не удалять: status = 'отклонён'
-- и причина в note. Статусы — как у payments.
-- ---------------------------------------------------------------------
CREATE TABLE tax_payments (
  id               serial PRIMARY KEY,
  payment_date     date NOT NULL,              -- дата оплаты (дата платёжки)
  tax_kind         text NOT NULL,              -- ПДВ, ЄП, ЄСВ, ПДФО, військовий збір, акциз, ліцензія, …
  period           text,                       -- за какой период, как в назначении: «жовтень 2026», «III квартал 2026»
  amount           numeric(12,2) NOT NULL,
  nd               text,                       -- номер платёжки из общего счётчика settings.privat_last_nd
  purpose          text,                       -- назначение платежа
  recipient        text,                       -- получатель (ГУ ДПС, казначейство …)
  recipient_edrpou text,                       -- код получателя
  recipient_iban   text,                       -- счёт получателя
  method           text NOT NULL DEFAULT 'Приват24' CHECK (method IN ('Приват24','наличные','другое')),
  status           text NOT NULL DEFAULT 'черновик'
    CHECK (status IN ('черновик','создан в Приват24','подписан','проведён','отклонён')),
  bank_doc_no      text,                       -- номер документа в банке (из выписки)
  bank_tx_id       text UNIQUE,                -- идентификатор операции из выписки (защита от дублей)
  note             text,
  created_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT tax_payments_amount_positive CHECK (amount > 0),
  CONSTRAINT tax_payments_kind_not_blank CHECK (btrim(tax_kind) <> '')
);

-- Один номер платёжки — одна строка налога (отклонённые не считаются).
CREATE UNIQUE INDEX tax_payments_nd_uq ON tax_payments (nd) WHERE nd IS NOT NULL AND status <> 'отклонён';
CREATE INDEX tax_payments_date_idx ON tax_payments (payment_date);
CREATE INDEX tax_payments_kind_idx ON tax_payments (tax_kind);

CREATE TRIGGER tax_payments_change_log AFTER UPDATE OR DELETE ON tax_payments
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();

-- ---------------------------------------------------------------------
-- 2. Отчёты
-- v_tax_payments — все строки, новые сверху; counted = входит в «оплачено».
-- v_tax_summary  — итоги по месяцу оплаты и виду налога:
--   paid    — проведено банком,
--   pending — черновик / создан в Приват24 / подписан (ещё не прошло).
-- Отклонённые в итоги не входят.
-- ---------------------------------------------------------------------
CREATE VIEW v_tax_payments AS
SELECT t.id, t.payment_date, t.tax_kind, t.period, t.amount, t.nd, t.status,
       t.purpose, t.recipient, t.method, t.bank_doc_no, t.note,
       (t.status = 'проведён') AS counted
  FROM tax_payments t
 ORDER BY t.payment_date DESC, t.id DESC;

CREATE VIEW v_tax_summary AS
SELECT date_trunc('month', t.payment_date)::date AS month,
       t.tax_kind,
       sum(t.amount) FILTER (WHERE t.status = 'проведён')                                        AS paid,
       sum(t.amount) FILTER (WHERE t.status IN ('черновик','создан в Приват24','подписан'))       AS pending,
       count(*)                                                                                 AS payments
  FROM tax_payments t
 WHERE t.status <> 'отклонён'
 GROUP BY 1, 2
 ORDER BY 1 DESC, 2;

-- ---------------------------------------------------------------------
-- 3. Права
-- ---------------------------------------------------------------------
REVOKE ALL ON tax_payments, v_tax_payments, v_tax_summary FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON tax_payments TO claude_rw;
GRANT USAGE, SELECT ON SEQUENCE tax_payments_id_seq TO claude_rw;
GRANT SELECT ON v_tax_payments, v_tax_summary TO claude_rw;
GRANT SELECT ON tax_payments, v_tax_payments, v_tax_summary TO viewer_ro;

DO $$
BEGIN
  IF has_table_privilege('claude_rw', 'tax_payments', 'DELETE')
     OR has_table_privilege('claude_rw', 'tax_payments', 'TRUNCATE') THEN
    RAISE EXCEPTION 'claude_rw может удалять из tax_payments; так быть не должно';
  END IF;
  IF has_table_privilege('viewer_ro', 'tax_payments', 'INSERT')
     OR has_table_privilege('viewer_ro', 'tax_payments', 'UPDATE')
     OR has_table_privilege('viewer_ro', 'tax_payments', 'DELETE') THEN
    RAISE EXCEPTION 'viewer_ro может менять tax_payments; так быть не должно';
  END IF;
  IF NOT has_table_privilege('viewer_ro', 'v_tax_summary', 'SELECT') THEN
    RAISE EXCEPTION 'viewer_ro не может читать v_tax_summary';
  END IF;
END $$;

INSERT INTO schema_migrations (version) VALUES ('004_taxes');

COMMIT;
