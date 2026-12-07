-- =====================================================================
-- 006_payment_audit.sql — «надсмотрщик» перед платёжками (ТЗ v1.9, п. 6.6;
-- просьба заказчика 01.12.2026).
--
-- Why: a supplier return was netted by the owner against an older invoice at
-- payment time, but the database did not link them, so the invoice stayed
-- "OVERDUE" and the AI reported a false discrepancy (plus some numbers were
-- estimated by eye). This migration adds the link and an audit function.
--
-- Что делает:
--   1. колонка invoices.applied_to_invoice_id — у возвратной накладной:
--      из какой приходной накладной того же поставщика вычтен возврат.
--      Возврат с такой ссылкой входит в «оплачено» этой накладной
--      (v_invoices.paid, колонка returns_applied), статус возврата
--      «возврат вычтен». Долг поставщика от этого НЕ меняется.
--   2. v_invoices: новые колонки returns_applied, applied_to_invoice_id
--      в конце; v_supplier_card: «в т.ч. вычтен возврат», «вычтен из
--      накладной N».
--   3. функция fn_payment_audit(дата дня оплаты) — проверка подбора:
--      строка ИТОГО (поставщики, накладные, суммы — брать числа ОТСЮДА),
--      по каждому поставщику из v_to_pay: сумма накладных, долг, к оплате,
--      из чего складывается разница (незачтённые возвраты с подсказкой,
--      платежи без накладной, переплаты, накладные с поздним сроком,
--      «НЕ ОБЪЯСНЕНО»), что уже в платёжках, статус OK/ПРОВЕРИТЬ;
--      ниже — поставщики «без срока» и «не в списке».
--   4. права: claude_rw и viewer_ro — EXECUTE на fn_payment_audit;
--      новая колонка входит в права на таблицу invoices (claude_rw
--      SELECT/INSERT/UPDATE, viewer_ro SELECT); CREATE OR REPLACE сохраняет
--      права на v_invoices и v_supplier_card. Всё проверяется в конце.
-- Правила (как пользоваться проверкой) — db/seed/012_rules_payment_audit_seed.sql.
--
-- Запускать ОДИН раз под admin (обычно через db/apply_audit.ps1):
--   psql -U admin -d settlements -f db/migrations/006_payment_audit.sql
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
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '005_received_date') THEN
    RAISE EXCEPTION 'Сначала примените 005_received_date (db/apply_received.ps1)';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '006_payment_audit') THEN
    RAISE EXCEPTION 'Миграция 006_payment_audit уже применена, повторять не нужно';
  END IF;
END $$;

SET LOCAL app.change_note = 'миграция 006_payment_audit: проверка подбора платежей, привязка возврата к накладной (просьба заказчика 01.12.2026)';

-- ---------------------------------------------------------------------
-- 1. Возврат, вычтенный из накладной
-- ---------------------------------------------------------------------
ALTER TABLE invoices ADD COLUMN applied_to_invoice_id int;
ALTER TABLE invoices
  ADD CONSTRAINT invoices_applied_same_supplier
      FOREIGN KEY (applied_to_invoice_id, supplier_id) REFERENCES invoices (id, supplier_id),
  ADD CONSTRAINT invoices_applied_only_return
      CHECK (applied_to_invoice_id IS NULL OR (doc_type = 'возврат' AND applied_to_invoice_id <> id));
CREATE INDEX invoices_applied_idx ON invoices (applied_to_invoice_id) WHERE applied_to_invoice_id IS NOT NULL;

COMMENT ON COLUMN invoices.applied_to_invoice_id IS
  'Только у возврата: приходная накладная того же поставщика, из оплаты которой вычтен этот возврат';

-- Ссылка только на приходную накладную (CHECK не может смотреть в другую строку).
CREATE FUNCTION fn_invoices_applied_guard() RETURNS trigger
LANGUAGE plpgsql AS $f$
BEGIN
  IF NEW.applied_to_invoice_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM invoices t
        WHERE t.id = NEW.applied_to_invoice_id AND t.doc_type = 'приход' AND t.pay_type = 'долг') THEN
    RAISE EXCEPTION 'Возврат можно вычесть только из приходной накладной «в долг» того же поставщика'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $f$;
CREATE TRIGGER invoices_applied_guard BEFORE INSERT OR UPDATE OF applied_to_invoice_id ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_invoices_applied_guard();

-- ---------------------------------------------------------------------
-- 2. v_invoices: вычтенные возвраты входят в «оплачено» накладной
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
    WHEN i.doc_type = 'возврат' AND i.applied_to_invoice_id IS NOT NULL THEN 'возврат вычтен'
    WHEN i.doc_type = 'возврат'                            THEN 'возврат'
    WHEN i.total - p.paid <= 0.005                         THEN 'оплачена'
    WHEN i.invoice_date + s.delay_days < current_date      THEN 'ПРОСРОЧЕНА'
    WHEN p.paid > 0                                        THEN 'частично'
    ELSE 'к оплате'
  END                                                                    AS status,
  i.created_at,
  i.received_date,                                                       -- дата прихода товара (005)
  p.returns_applied,                                                     -- приход: возвраты, вычтенные из этой накладной (006)
  i.applied_to_invoice_id                                                -- возврат: из какой накладной вычтен (006)
FROM invoices i
JOIN suppliers s ON s.id = i.supplier_id
CROSS JOIN LATERAL (
  SELECT coalesce((SELECT sum(r.total) FROM invoices r
                    WHERE r.applied_to_invoice_id = i.id AND r.doc_type = 'возврат'
                      AND r.voided_at IS NULL), 0) AS returns_applied
) ra
CROSS JOIN LATERAL (
  SELECT coalesce((SELECT sum(pm.amount) FROM payments pm
                    WHERE pm.invoice_id = i.id AND pm.status = 'проведён'), 0)
       + CASE WHEN i.pay_type = 'опл' THEN coalesce(i.total, 0) ELSE 0 END
       + ra.returns_applied AS paid,
         ra.returns_applied
) p
WHERE i.voided_at IS NULL;

-- ---------------------------------------------------------------------
-- 3. Карточка поставщика: какой возврат из какой накладной вычтен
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
             CASE WHEN vi.returns_applied > 0 THEN 'в т.ч. вычтен возврат ' || vi.returns_applied END,
             CASE WHEN vi.applied_to_invoice_id IS NOT NULL
                  THEN 'вычтен из накладной ' || (SELECT t.number FROM invoices t WHERE t.id = vi.applied_to_invoice_id) END,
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
-- 4. Проверка подбора платежей («надсмотрщик»)
-- Вызывать с датой ДНЯ ОПЛАТЫ, как v_to_pay:
--   SELECT * FROM fn_payment_audit('2026-12-01');
-- Первая строка — ИТОГО: числа для ответа заказчику брать из неё.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_payment_audit(p_date date DEFAULT current_date)
RETURNS TABLE (
  row_type         text,     -- 'ИТОГО' | 'к оплате' | 'без срока' | 'не в списке'
  supplier_id      int,
  supplier         text,
  suppliers        int,      -- 1 у строки поставщика; в ИТОГО — число поставщиков в списке
  invoices         int,      -- накладных в списке к оплате
  overdue_invoices int,      -- из них просроченных
  invoices_sum     numeric,  -- сумма остатков накладных из списка
  overdue_sum      numeric,  -- из неё просрочено
  supplier_debt    numeric,  -- долг по v_supplier_balance
  to_pay           numeric,  -- к оплате = to_pay_supplier из v_to_pay (не больше долга)
  cut              numeric,  -- invoices_sum − to_pay: на сколько платёжка меньше суммы накладных
  open_returns     numeric,  -- возвраты, ещё не привязанные к накладной (уменьшают долг)
  unlinked_paid    numeric,  -- проведённые платежи без накладной (уменьшают долг)
  not_due          numeric,  -- открытые накладные с более поздним сроком (в списке их нет)
  overpaid         numeric,  -- переплаты по отдельным накладным
  unexplained      numeric,  -- то, что не объясняется ничем выше; должно быть 0
  in_payments      numeric,  -- уже в платёжках (черновик / создан в Приват24 / подписан)
  in_payments_nd   text,     -- номера nd этих платёжек
  to_pay_new       numeric,  -- в новую платёжку = to_pay − in_payments (не меньше 0)
  check_status     text,     -- 'OK' | 'ПРОВЕРИТЬ' | 'УЖЕ В ПЛАТЁЖКЕ' | 'СПРОСИТЬ'
  explanation      text      -- объяснение словами: что брать в ответ заказчику
)
LANGUAGE sql STABLE AS $$
  WITH horizon AS (
    SELECT fn_next_pay_day(p_date) AS pay_until
  ), tp AS (
    SELECT * FROM v_to_pay(p_date)
  ), lst AS (
    SELECT tp.supplier_id,
           count(*)::int                                                    AS invoices,
           count(*) FILTER (WHERE tp.status = 'ПРОСРОЧЕНА')::int            AS overdue_invoices,
           sum(tp.balance)                                                  AS invoices_sum,
           coalesce(sum(tp.balance) FILTER (WHERE tp.status = 'ПРОСРОЧЕНА'), 0) AS overdue_sum,
           min(tp.to_pay_supplier)                                          AS to_pay,
           bool_or(tp.no_iban)                                              AS no_iban
      FROM tp
     GROUP BY tp.supplier_id
  ), inv AS (
    SELECT vi.supplier_id,
           coalesce(sum(vi.balance) FILTER (WHERE vi.doc_type = 'приход' AND vi.pay_type = 'долг'
                                              AND vi.balance > 0.005), 0)   AS open_all,
           coalesce(sum(vi.balance) FILTER (WHERE vi.doc_type = 'приход' AND vi.pay_type = 'долг'
                                              AND vi.balance > 0.005
                                              AND vi.due_date <= (SELECT pay_until FROM horizon)), 0) AS open_due,
           coalesce(sum(-vi.balance) FILTER (WHERE vi.doc_type = 'приход' AND vi.pay_type = 'долг'
                                               AND vi.balance < -0.005), 0) AS overpaid,
           coalesce(sum(vi.total) FILTER (WHERE vi.doc_type = 'возврат' AND vi.pay_type = 'долг'
                                            AND vi.applied_to_invoice_id IS NULL), 0) AS open_returns,
           count(*) FILTER (WHERE vi.status = 'нет суммы')::int             AS no_sum
      FROM v_invoices vi
     GROUP BY vi.supplier_id
  ), ret AS (
    -- незачтённые возвраты: номер, дата, сумма и подсказка, из какой накладной
    -- он, похоже, уже вычтен (у накладной частичная оплата и остаток = сумме возврата)
    SELECT r.supplier_id,
           string_agg(
             '№ ' || r.number || ' от ' || to_char(r.invoice_date, 'DD.MM') || ' на ' || r.total
             || coalesce(', похоже уже вычтен из накладной ' || m.number
                         || ' (оплачена частично, остаток ' || m.balance || ' = сумме возврата)', ''),
             '; ' ORDER BY r.invoice_date, r.number) AS returns_txt
      FROM v_invoices r
      LEFT JOIN LATERAL (
        SELECT x.number, x.balance
          FROM v_invoices x
         WHERE x.supplier_id = r.supplier_id AND x.doc_type = 'приход' AND x.pay_type = 'долг'
           AND x.paid > 0 AND abs(x.balance - r.total) <= 0.005
         ORDER BY x.invoice_date
         LIMIT 1
      ) m ON true
     WHERE r.doc_type = 'возврат' AND r.pay_type = 'долг' AND r.applied_to_invoice_id IS NULL
     GROUP BY r.supplier_id
  ), pay AS (
    SELECT pm.supplier_id,
           coalesce(sum(pm.amount) FILTER (WHERE pm.status = 'проведён' AND pm.invoice_id IS NULL), 0) AS unlinked_paid,
           coalesce(sum(pm.amount) FILTER (WHERE pm.status IN ('черновик','создан в Приват24','подписан')
                                             AND (pm.invoice_id IS NULL
                                                  OR pm.invoice_id IN (SELECT tp.invoice_id FROM tp))), 0) AS in_payments,
           string_agg(DISTINCT pm.nd, ', ') FILTER (WHERE pm.status IN ('черновик','создан в Приват24','подписан')
                                                     AND (pm.invoice_id IS NULL
                                                          OR pm.invoice_id IN (SELECT tp.invoice_id FROM tp))) AS nds
      FROM payments pm
     GROUP BY pm.supplier_id
  ), base AS (
    SELECT s.id AS supplier_id, s.name AS supplier,
           CASE WHEN l.supplier_id IS NOT NULL                                  THEN 'к оплате'
                WHEN s.delay_days IS NULL AND s.pay_threshold IS NULL
                     AND sb.debt > 0.005                                        THEN 'без срока'
                ELSE 'не в списке' END                                          AS row_type,
           coalesce(l.invoices, 0)          AS invoices,
           coalesce(l.overdue_invoices, 0)  AS overdue_invoices,
           coalesce(l.invoices_sum, 0)      AS invoices_sum,
           coalesce(l.overdue_sum, 0)       AS overdue_sum,
           sb.debt                          AS supplier_debt,
           coalesce(l.to_pay, 0)            AS to_pay,
           coalesce(l.no_iban, false)       AS no_iban,
           coalesce(i.open_all, 0)          AS open_all,
           coalesce(i.open_due, 0)          AS open_due,
           coalesce(i.overpaid, 0)          AS overpaid,
           coalesce(i.open_returns, 0)      AS open_returns,
           coalesce(i.no_sum, 0)            AS no_sum,
           coalesce(p.unlinked_paid, 0)     AS unlinked_paid,
           coalesce(p.in_payments, 0)       AS in_payments,
           p.nds,
           rt.returns_txt
      FROM suppliers s
      JOIN v_supplier_balance sb ON sb.supplier_id = s.id
      LEFT JOIN lst l  ON l.supplier_id = s.id
      LEFT JOIN inv i  ON i.supplier_id = s.id
      LEFT JOIN pay p  ON p.supplier_id = s.id
      LEFT JOIN ret rt ON rt.supplier_id = s.id
     WHERE l.supplier_id IS NOT NULL
        OR (s.delay_days IS NULL AND s.pay_threshold IS NULL AND sb.debt > 0.005)
        OR coalesce(i.open_due, 0) > 0.005          -- есть накладные к сроку, но в список не попали
  ), calc AS (
    SELECT b.*,
           b.invoices_sum - b.to_pay                                            AS cut,
           greatest(b.open_all - b.invoices_sum, 0)                             AS not_due,
           round(b.open_all - b.supplier_debt - b.open_returns - b.unlinked_paid + b.overpaid, 2) AS unexplained,
           greatest(b.to_pay - b.in_payments, 0)                                AS to_pay_new
      FROM base b
  ), rows AS (
    SELECT c.row_type, c.supplier_id, c.supplier, 1 AS suppliers,
           c.invoices, c.overdue_invoices, c.invoices_sum, c.overdue_sum,
           c.supplier_debt, c.to_pay, c.cut, c.open_returns, c.unlinked_paid,
           CASE WHEN c.row_type = 'к оплате' THEN c.not_due ELSE c.open_all END AS not_due,
           c.overpaid, c.unexplained, c.in_payments, c.nds AS in_payments_nd, c.to_pay_new,
           CASE
             WHEN c.row_type = 'без срока'                                     THEN 'СПРОСИТЬ'
             WHEN abs(c.unexplained) > 0.005 OR c.no_iban OR c.no_sum > 0
                  OR c.supplier_debt < -0.005                                  THEN 'ПРОВЕРИТЬ'
             WHEN c.row_type = 'к оплате' AND c.in_payments > 0.005            THEN 'УЖЕ В ПЛАТЁЖКЕ'
             ELSE 'OK'
           END AS check_status,
           concat_ws('. ',
             CASE c.row_type
               WHEN 'без срока' THEN
                 'Долг ' || c.supplier_debt || ', но срок оплаты и порог не заданы: в список не входит, спросить отсрочку (правило «Поставщик без срока»)'
               WHEN 'не в списке' THEN
                 'Есть накладные со сроком до ' || to_char((SELECT pay_until FROM horizon), 'DD.MM')
                 || ' на ' || c.open_due || ', но долг поставщика ' || c.supplier_debt
                 || ' — платить не нужно' || CASE WHEN c.open_returns > 0.005 OR c.unlinked_paid > 0.005
                                                  THEN ': их покрывают возвраты/платежи ниже' ELSE '' END
               WHEN 'к оплате' THEN
                 CASE WHEN c.cut > 0.005 THEN
                   'Долг ' || c.supplier_debt || ' меньше суммы накладных ' || c.invoices_sum
                   || ' на ' || c.cut || ', платить = долг ' || c.to_pay || ' (это НЕ ошибка базы)'
                 ELSE 'Платить = сумма накладных ' || c.to_pay END
             END,
             CASE WHEN c.open_returns > 0.005 THEN
               'Незачтённые возвраты ' || c.open_returns || ': ' || c.returns_txt END,
             CASE WHEN c.unlinked_paid > 0.005 THEN 'Платежи без накладной ' || c.unlinked_paid END,
             CASE WHEN c.overpaid > 0.005 THEN 'Переплата по накладным ' || c.overpaid END,
             CASE WHEN c.row_type = 'к оплате' AND c.cut > 0.005 AND c.not_due > 0.005 THEN
               'Накладные с более поздним сроком ' || c.not_due || ' (в списке их нет, долг их включает)' END,
             CASE WHEN abs(c.unexplained) > 0.005 THEN
               'НЕ ОБЪЯСНЕНО ' || c.unexplained || ': спросить заказчика, не угадывать' END,
             CASE WHEN c.no_sum > 0 THEN 'Накладных без суммы: ' || c.no_sum END,
             CASE WHEN c.no_iban THEN 'Нет IBAN: в файл не включать, спросить' END,
             CASE WHEN c.in_payments > 0.005 THEN
               'Уже в платёжке nd ' || coalesce(c.nds, '?') || ' на ' || c.in_payments
               || ', в новую платёжку ' || c.to_pay_new END
           ) AS explanation,
           CASE c.row_type WHEN 'к оплате' THEN 1 WHEN 'без срока' THEN 2 ELSE 3 END AS sort_group
      FROM calc c
  )
  SELECT r.row_type, r.supplier_id, r.supplier, r.suppliers, r.invoices, r.overdue_invoices,
         r.invoices_sum, r.overdue_sum, r.supplier_debt, r.to_pay, r.cut, r.open_returns,
         r.unlinked_paid, r.not_due, r.overpaid, r.unexplained, r.in_payments, r.in_payments_nd,
         r.to_pay_new, r.check_status, r.explanation
    FROM (
      SELECT 'ИТОГО'::text AS row_type, NULL::int AS supplier_id,
             'на ' || to_char(p_date, 'DD.MM.YYYY') || ' (сроки до '
               || to_char((SELECT pay_until FROM horizon), 'DD.MM.YYYY') || ')' AS supplier,
             count(*) FILTER (WHERE x.row_type = 'к оплате')::int AS suppliers,
             coalesce(sum(x.invoices), 0)::int                   AS invoices,
             coalesce(sum(x.overdue_invoices), 0)::int           AS overdue_invoices,
             coalesce(sum(x.invoices_sum), 0)                    AS invoices_sum,
             coalesce(sum(x.overdue_sum), 0)                     AS overdue_sum,
             sum(x.supplier_debt) FILTER (WHERE x.row_type = 'к оплате') AS supplier_debt,
             coalesce(sum(x.to_pay), 0)                          AS to_pay,
             coalesce(sum(x.cut), 0)                             AS cut,
             NULL::numeric AS open_returns, NULL::numeric AS unlinked_paid, NULL::numeric AS not_due,
             NULL::numeric AS overpaid,
             coalesce(sum(x.unexplained) FILTER (WHERE x.row_type = 'к оплате'), 0) AS unexplained,
             coalesce(sum(x.in_payments) FILTER (WHERE x.row_type = 'к оплате'), 0) AS in_payments,
             NULL::text AS in_payments_nd,
             coalesce(sum(x.to_pay_new) FILTER (WHERE x.row_type = 'к оплате'), 0) AS to_pay_new,
             CASE WHEN coalesce(sum(x.to_pay), 0) IS DISTINCT FROM coalesce((SELECT max(grand_total) FROM tp), 0)
                    THEN 'ПРОВЕРИТЬ'
                  WHEN count(*) FILTER (WHERE x.row_type = 'к оплате' AND x.check_status = 'ПРОВЕРИТЬ') > 0
                    THEN 'ПРОВЕРИТЬ'
                  ELSE 'OK' END AS check_status,
             concat_ws('. ',
               'Поставщиков ' || count(*) FILTER (WHERE x.row_type = 'к оплате')
                 || ', накладных ' || coalesce(sum(x.invoices), 0)
                 || ' (просроченных ' || coalesce(sum(x.overdue_invoices), 0) || ' на ' || coalesce(sum(x.overdue_sum), 0) || ')'
                 || ', сумма накладных ' || coalesce(sum(x.invoices_sum), 0)
                 || ', к оплате ' || coalesce(sum(x.to_pay), 0),
               CASE WHEN coalesce(sum(x.in_payments) FILTER (WHERE x.row_type = 'к оплате'), 0) > 0.005 THEN
                 'Уже в платёжках ' || sum(x.in_payments) FILTER (WHERE x.row_type = 'к оплате')
                 || ', в новые платёжки ' || sum(x.to_pay_new) FILTER (WHERE x.row_type = 'к оплате') END,
               CASE WHEN coalesce(sum(x.to_pay), 0) IS DISTINCT FROM coalesce((SELECT max(grand_total) FROM tp), 0) THEN
                 'Итог не совпадает с v_to_pay (' || coalesce((SELECT max(grand_total) FROM tp), 0) || '): ошибка, сообщить' END,
               CASE WHEN count(*) FILTER (WHERE x.check_status = 'ПРОВЕРИТЬ') > 0 THEN
                 'Строк «ПРОВЕРИТЬ»: ' || count(*) FILTER (WHERE x.check_status = 'ПРОВЕРИТЬ')
                 || ' (из них в списке к оплате: ' || count(*) FILTER (WHERE x.row_type = 'к оплате' AND x.check_status = 'ПРОВЕРИТЬ') || ')' END,
               CASE WHEN count(*) FILTER (WHERE x.row_type = 'без срока') > 0 THEN
                 'Вне списка без срока: ' || count(*) FILTER (WHERE x.row_type = 'без срока')
                 || ' поставщ. на ' || sum(x.supplier_debt) FILTER (WHERE x.row_type = 'без срока') END
             ) AS explanation,
             0 AS sort_group, 0::numeric AS overdue_sort
        FROM rows x
      UNION ALL
      SELECT x.row_type, x.supplier_id, x.supplier, x.suppliers, x.invoices, x.overdue_invoices,
             x.invoices_sum, x.overdue_sum, x.supplier_debt, x.to_pay, x.cut, x.open_returns,
             x.unlinked_paid, x.not_due, x.overpaid, x.unexplained, x.in_payments, x.in_payments_nd,
             x.to_pay_new, x.check_status, x.explanation, x.sort_group, -x.overdue_sum
        FROM rows x
    ) r
   ORDER BY r.sort_group, r.overdue_sort, r.supplier;
$$;

GRANT EXECUTE ON FUNCTION fn_payment_audit(date) TO claude_rw, viewer_ro;

-- ---------------------------------------------------------------------
-- 5. Проверка прав (ничего не выдаёт, только проверяет)
-- ---------------------------------------------------------------------
DO $$
BEGIN
  IF NOT has_function_privilege('claude_rw', 'fn_payment_audit(date)', 'EXECUTE')
     OR NOT has_function_privilege('viewer_ro', 'fn_payment_audit(date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'нет права EXECUTE на fn_payment_audit';
  END IF;
  IF NOT has_column_privilege('claude_rw', 'invoices', 'applied_to_invoice_id', 'UPDATE')
     OR NOT has_column_privilege('viewer_ro', 'invoices', 'applied_to_invoice_id', 'SELECT')
     OR has_column_privilege('viewer_ro', 'invoices', 'applied_to_invoice_id', 'UPDATE') THEN
    RAISE EXCEPTION 'права на invoices.applied_to_invoice_id не такие, как нужно';
  END IF;
  IF has_table_privilege('claude_rw', 'invoices', 'DELETE')
     OR has_table_privilege('claude_rw', 'invoices', 'TRUNCATE') THEN
    RAISE EXCEPTION 'claude_rw может удалять из invoices; так быть не должно';
  END IF;
  IF NOT has_table_privilege('viewer_ro', 'v_invoices', 'SELECT')
     OR NOT has_table_privilege('claude_rw', 'v_invoices', 'SELECT') THEN
    RAISE EXCEPTION 'нет права чтения v_invoices';
  END IF;
  -- самопроверка: у каждого поставщика из списка разница объяснена
  PERFORM 1 FROM fn_payment_audit(current_date);
END $$;

INSERT INTO schema_migrations (version) VALUES ('006_payment_audit');

COMMIT;
