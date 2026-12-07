-- =====================================================================
-- 010_due_from_received.sql — срок оплаты считается от даты прихода
-- (ТЗ v1.18, п. 3; решение Сергія 02.12.2026).
--
-- Было:  due_date = invoice_date + suppliers.delay_days
-- Стало: due_date = COALESCE(received_date, invoice_date) + suppliers.delay_days
--
-- Зачем: накладная бывает датирована раньше, чем товар привезли (30.11,
-- а привезли 01.12). Срок считается от реальной поставки, тогда такие
-- накладные не попадают в список к оплате раньше времени. Дату поставки в
-- платёжках база уже берёт из received_date (миграция 007).
--
-- Что делает: в представлении v_invoices меняет ДВА места — колонку due_date
-- и условие статуса «ПРОСРОЧЕНА». Остальное не трогает: набор и порядок
-- колонок те же, поэтому CREATE OR REPLACE VIEW; права и комментарии
-- сохраняются, v_to_pay, fn_payment_audit, fn_payment_split подхватывают
-- правку сами. Проверяет, что replace заменил ровно 2 места и что после
-- правки due_date у всех накладных = COALESCE(received_date, invoice_date)
-- + delay_days; иначе откат.
--
-- Запускать ОДИН раз под admin (обычно через db/apply_due_received.ps1):
--   psql -U admin -d settlements -f db/migrations/010_due_from_received.sql
-- Одна транзакция: при ошибке ничего не меняется.
-- Приёмка после применения: tests/acceptance_010.sql (читает, ничего не меняет).
-- =====================================================================
\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

DO $$
BEGIN
  IF current_user <> 'admin' THEN
    RAISE EXCEPTION 'Запускайте миграцию под ролью admin (сейчас: %)', current_user;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '009_counterparties_1c') THEN
    RAISE EXCEPTION 'Сначала примените 009_counterparties_1c (db/apply_counterparties.ps1)';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '010_due_from_received') THEN
    RAISE EXCEPTION 'Миграция 010_due_from_received уже применена, повторять не нужно';
  END IF;
END $$;

DO $$
DECLARE
  old_expr constant text := '(i.invoice_date + s.delay_days)';
  new_expr constant text := '(COALESCE(i.received_date, i.invoice_date) + s.delay_days)';
  d   text;
  cnt int;
BEGIN
  d   := pg_get_viewdef('public.v_invoices'::regclass);
  cnt := (length(d) - length(replace(d, old_expr, ''))) / length(old_expr);
  IF cnt <> 2 THEN
    RAISE EXCEPTION 'В v_invoices найдено % мест «%» вместо 2 (due_date и «ПРОСРОЧЕНА»); ничего не изменено', cnt, old_expr;
  END IF;
  d := replace(d, old_expr, new_expr);
  EXECUTE 'CREATE OR REPLACE VIEW public.v_invoices AS ' || rtrim(rtrim(d), ';');

  d := pg_get_viewdef('public.v_invoices'::regclass);
  IF position('i.invoice_date + s.delay_days' IN d) > 0 THEN
    RAISE EXCEPTION 'После замены в v_invoices осталось «i.invoice_date + s.delay_days»';
  END IF;
  cnt := (length(d) - length(replace(d, 'COALESCE(i.received_date, i.invoice_date) + s.delay_days', '')))
         / length('COALESCE(i.received_date, i.invoice_date) + s.delay_days');
  IF cnt <> 2 THEN
    RAISE EXCEPTION 'После замены в v_invoices % мест с датой прихода вместо 2', cnt;
  END IF;
  RAISE NOTICE 'v_invoices: заменено мест: 2 (due_date и «ПРОСРОЧЕНА»)';
END $$;

-- Проверка на данных: срок у всех накладных = дата прихода (или дата накладной) + отсрочка
DO $$
DECLARE n int;
BEGIN
  SELECT count(*) INTO n
    FROM v_invoices v
    JOIN invoices  i ON i.id = v.id
    JOIN suppliers s ON s.id = i.supplier_id
   WHERE v.due_date IS DISTINCT FROM (coalesce(i.received_date, i.invoice_date) + s.delay_days);
  IF n <> 0 THEN
    RAISE EXCEPTION 'У % накладных due_date не равен дате прихода + отсрочке', n;
  END IF;
  IF NOT has_table_privilege('claude_rw', 'v_invoices', 'SELECT')
     OR NOT has_table_privilege('viewer_ro', 'v_invoices', 'SELECT') THEN
    RAISE EXCEPTION 'Пропало право SELECT на v_invoices';
  END IF;
END $$;

INSERT INTO schema_migrations (version) VALUES ('010_due_from_received');

COMMIT;
