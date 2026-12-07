-- =====================================================================
-- 005_received_date.sql — дата фактического прихода товара в накладной
-- (ТЗ v1.8, п. 3; решение заказчика 01.12.2026).
--
-- invoice_date  — дата с шапки накладной (как было; от неё считается срок
--                 оплаты due_date, это не меняется);
-- received_date — когда товар реально пришёл в магазин (называет заказчик).
--
-- Что делает:
--   1. колонка invoices.received_date (date, может быть пустой) и перенос
--      в неё дат из примечаний «Принято: дд.мм.гггг»;
--   2. v_invoices: колонка received_date в конце списка;
--   3. v_supplier_card: в info «пришла дд.мм.гггг», если дата прихода
--      отличается от даты накладной;
--   4. права: у claude_rw на invoices уже SELECT/INSERT/UPDATE на всю
--      таблицу (новая колонка входит), у viewer_ro — SELECT на всю таблицу;
--      CREATE OR REPLACE сохраняет права на v_invoices и v_supplier_card.
--      Миграция только проверяет это и что DELETE у claude_rw по-прежнему нет.
-- Права claude_rw на rules (INSERT/UPDATE по колонкам, без locked и DELETE)
-- выданы в 002_rules и не меняются: INSERT в rules нужно писать со списком
-- колонок (scope, supplier_id, shop, category, title, body, source, author,
-- active) — без locked, created_by, created_at, updated_at.
--
-- Запускать ОДИН раз под admin (обычно через db/apply_received.ps1):
--   psql -U admin -d settlements -f db/migrations/005_received_date.sql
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
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '004_taxes') THEN
    RAISE EXCEPTION 'Сначала примените 004_taxes (db/apply_taxes.ps1)';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '005_received_date') THEN
    RAISE EXCEPTION 'Миграция 005_received_date уже применена, повторять не нужно';
  END IF;
END $$;

SET LOCAL app.change_note = 'миграция 005_received_date: дата прихода накладной (решение заказчика 01.12.2026)';

-- ---------------------------------------------------------------------
-- 1. Колонка
-- ---------------------------------------------------------------------
ALTER TABLE invoices ADD COLUMN IF NOT EXISTS received_date date;
COMMENT ON COLUMN invoices.received_date IS
  'Дата фактического прихода товара в магазин; invoice_date — дата с шапки накладной';
COMMENT ON COLUMN invoices.invoice_date IS
  'Дата с шапки накладной; от неё считается срок оплаты (due_date)';

-- Перенос дат из примечаний: пока колонки не было, Claude писал дату прихода
-- в note как «Принято: дд.мм.гггг». Примечание не меняется, запись идёт в
-- журнал изменений (change_log) с причиной из app.change_note.
-- Неверная дата (например 31.11) не останавливает миграцию: строка
-- пропускается с NOTICE, её дату Claude внесёт вручную.
DO $$
DECLARE
  r record;
  n int := 0;
BEGIN
  FOR r IN SELECT id, substring(note FROM 'Принято:\s*(\d{2}\.\d{2}\.\d{4})') AS d
             FROM invoices
            WHERE received_date IS NULL
              AND note ~ 'Принято:\s*\d{2}\.\d{2}\.\d{4}'
  LOOP
    BEGIN
      UPDATE invoices SET received_date = to_date(r.d, 'DD.MM.YYYY') WHERE id = r.id;
      n := n + 1;
    EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
      RAISE NOTICE 'накладная id=%: дата «%» не распознана, перенести вручную', r.id, r.d;
    END;
  END LOOP;
  RAISE NOTICE 'Даты прихода перенесены из примечаний: %', n;
END $$;

-- ---------------------------------------------------------------------
-- 2. v_invoices — та же, плюс received_date в конце
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_invoices AS
SELECT
  i.id,
  i.supplier_id,
  s.name        AS supplier,
  s.short_name,
  i.invoice_date,
  i.number,
  i.shop,
  i.doc_type,
  i.pay_type,
  i.paid_by,
  i.total,
  i.vat,
  i.vat_calc,
  i.retail,
  i.comment_1c,
  i.is_opening,
  i.note,
  CASE i.doc_type WHEN 'возврат' THEN -1 ELSE 1 END                      AS sign,
  CASE i.doc_type WHEN 'возврат' THEN -i.total  ELSE i.total  END        AS total_signed,
  CASE i.doc_type WHEN 'возврат' THEN -i.vat    ELSE i.vat    END        AS vat_signed,
  CASE i.doc_type WHEN 'возврат' THEN -i.retail ELSE i.retail END        AS retail_signed,
  round(i.retail / nullif(i.total, 0), 4)                                AS markup_k,
  round((i.retail / nullif(i.total, 0) - 1) * 100, 2)                    AS markup_pct,
  i.invoice_date + s.delay_days                                          AS due_date,
  p.paid,
  i.total - p.paid                                                       AS balance,
  CASE
    WHEN i.total IS NULL                                   THEN 'нет суммы'
    WHEN i.doc_type = 'возврат'                            THEN 'возврат'
    WHEN i.total - p.paid <= 0.005                         THEN 'оплачена'
    WHEN i.invoice_date + s.delay_days < current_date      THEN 'ПРОСРОЧЕНА'
    WHEN p.paid > 0                                        THEN 'частично'
    ELSE 'к оплате'
  END                                                                    AS status,
  i.created_at,
  i.received_date                                                        -- дата прихода товара (005)
FROM invoices i
JOIN suppliers s ON s.id = i.supplier_id
CROSS JOIN LATERAL (
  SELECT coalesce((SELECT sum(pm.amount) FROM payments pm
                    WHERE pm.invoice_id = i.id AND pm.status = 'проведён'), 0)
       + CASE WHEN i.pay_type = 'опл' THEN coalesce(i.total, 0) ELSE 0 END AS paid
) p
WHERE i.voided_at IS NULL;

-- ---------------------------------------------------------------------
-- 3. Карточка поставщика: «пришла дд.мм.гггг», если не в день накладной
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION v_supplier_card(p_supplier_id int)
RETURNS TABLE (
  section     text,
  dt          date,
  doc_no      text,
  doc_type    text,
  shop        text,
  amount      numeric,
  paid        numeric,
  balance     numeric,
  status      text,
  bank_doc_no text,
  invoice_no  text,
  info        text
)
LANGUAGE sql STABLE AS $$
  SELECT x.section, x.dt, x.doc_no, x.doc_type, x.shop, x.amount, x.paid, x.balance,
         x.status, x.bank_doc_no, x.invoice_no, x.info
  FROM (
    SELECT 'реквизиты'::text, NULL::date, NULL::text, NULL::text, NULL::text,
           NULL::numeric, NULL::numeric, NULL::numeric, NULL::text, NULL::text, NULL::text,
           concat_ws('; ',
             s.name,
             'ЕДРПОУ: ' || coalesce(s.edrpou, '—'),
             'IBAN: '   || coalesce(s.iban, 'НЕТ'),
             CASE WHEN s.iban2 IS NOT NULL THEN 'IBAN 2: ' || s.iban2 END,
             CASE WHEN s.delay_days IS NOT NULL THEN 'отсрочка: ' || s.delay_days || ' дн.'
                  WHEN s.pay_threshold IS NOT NULL THEN 'порог оплаты: ' || s.pay_threshold
                  ELSE 'срок/порог: не задан' END,
             CASE WHEN s.vat_payer THEN 'плательщик ПДВ' ELSE 'без ПДВ' END,
             CASE WHEN s.goods_group IS NOT NULL THEN 'группа товара: ' || s.goods_group END,
             CASE WHEN NOT s.active THEN 'НЕАКТИВЕН' END),
           0 AS sort_section, NULL::date AS sort_dt, 0 AS sort_id
      FROM suppliers s
     WHERE s.id = p_supplier_id
    UNION ALL
    SELECT 'накладная', vi.invoice_date, vi.number, vi.doc_type, vi.shop,
           vi.total, vi.paid, vi.balance, vi.status, NULL, NULL,
           concat_ws('; ',
             CASE WHEN vi.pay_type = 'опл' THEN 'оплачена сразу' || coalesce(' (' || vi.paid_by || ')', '') END,
             CASE WHEN vi.doc_type = 'приход' AND vi.due_date IS NOT NULL
                  THEN 'срок ' || to_char(vi.due_date, 'DD.MM.YYYY') END,
             CASE WHEN vi.received_date IS NOT NULL AND vi.received_date <> vi.invoice_date
                  THEN 'пришла ' || to_char(vi.received_date, 'DD.MM.YYYY') END,
             vi.note),
           1, vi.invoice_date, vi.id
      FROM v_invoices vi
     WHERE vi.supplier_id = p_supplier_id
    UNION ALL
    SELECT 'платёж', pm.payment_date, pm.nd, pm.method, NULL,
           pm.amount, NULL, NULL, pm.status, pm.bank_doc_no, i.number,
           concat_ws('; ', pm.purpose, pm.note),
           2, pm.payment_date, pm.id
      FROM payments pm
      LEFT JOIN invoices i ON i.id = pm.invoice_id
     WHERE pm.supplier_id = p_supplier_id
    UNION ALL
    SELECT 'итого', NULL, NULL, NULL, NULL,
           sb.purchased, sb.paid, sb.debt, sb.pay_flag, NULL, NULL,
           concat_ws('; ', 'закуплено ' || sb.purchased, 'возвраты ' || sb.returned,
                     'оплачено ' || sb.paid, 'долг ' || sb.debt, 'просрочено ' || sb.overdue,
                     CASE WHEN sb.no_sum_count > 0 THEN 'без суммы: ' || sb.no_sum_count END),
           3, NULL, 0
      FROM v_supplier_balance sb
     WHERE sb.supplier_id = p_supplier_id
  ) x (section, dt, doc_no, doc_type, shop, amount, paid, balance, status, bank_doc_no,
         invoice_no, info, sort_section, sort_dt, sort_id)
  ORDER BY x.sort_section, x.sort_dt, x.sort_id;
$$;

-- ---------------------------------------------------------------------
-- 4. Проверка прав (ничего не выдаёт, только проверяет)
-- ---------------------------------------------------------------------
DO $$
BEGIN
  IF NOT has_column_privilege('claude_rw', 'invoices', 'received_date', 'INSERT')
     OR NOT has_column_privilege('claude_rw', 'invoices', 'received_date', 'UPDATE') THEN
    RAISE EXCEPTION 'claude_rw не может записывать invoices.received_date';
  END IF;
  IF has_table_privilege('claude_rw', 'invoices', 'DELETE')
     OR has_table_privilege('claude_rw', 'invoices', 'TRUNCATE') THEN
    RAISE EXCEPTION 'claude_rw может удалять из invoices; так быть не должно';
  END IF;
  IF NOT has_column_privilege('viewer_ro', 'invoices', 'received_date', 'SELECT')
     OR NOT has_table_privilege('viewer_ro', 'v_invoices', 'SELECT')
     OR NOT has_table_privilege('claude_rw', 'v_invoices', 'SELECT') THEN
    RAISE EXCEPTION 'нет права чтения received_date / v_invoices';
  END IF;
  IF NOT has_column_privilege('claude_rw', 'rules', 'body', 'INSERT')
     OR NOT has_column_privilege('claude_rw', 'rules', 'body', 'UPDATE')
     OR has_column_privilege('claude_rw', 'rules', 'locked', 'UPDATE')
     OR has_table_privilege('claude_rw', 'rules', 'DELETE') THEN
    RAISE EXCEPTION 'права claude_rw на rules не такие, как в 002_rules';
  END IF;
END $$;

INSERT INTO schema_migrations (version) VALUES ('005_received_date');

COMMIT;
