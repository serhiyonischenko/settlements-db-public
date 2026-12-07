-- =====================================================================
-- 011_pay_fixed.sql — оплата фиксированной суммой одной платёжкой
-- (решение Сергія 02.12.2026, ТЗ v1.19 п. 6.8).
--
-- Поставщики без срока (delay_days пусто), у которых задана
-- suppliers.pay_fixed_amount: когда долг ≥ pay_threshold, платим ровно
-- pay_fixed_amount (не больше долга) ОДНОЙ платёжкой, без разбивки по датам
-- поставки и без номеров накладных; остаток долга ждёт следующих дней
-- проплат. Назначение: «Оплата за <группа> часткове погашення
-- заборгованості, у т.ч. ПДВ 20% … грн» («часткове» — если платёж меньше
-- долга). Платёж записывается одной строкой payments с invoice_id пусто.
-- Сейчас так платятся: Bakery B 20 000, Supplier A 10 000,
-- Dairy 3 000 — числа задаёт db/seed/023_pay_fixed_seed.sql.
--
-- Что меняется:
--   1. suppliers.pay_fixed_amount numeric(12,2) (> 0), права — от таблицы.
--   2. v_to_pay: to_pay_supplier такого поставщика = least(pay_fixed_amount, долг).
--   3. fn_payment_audit: explanation «Фиксированная сумма одной платёжкой …».
--   4. fn_payment_split_lines: все накладные поставщика — одна платёжка
--      (один pay_no), возвраты из них не вычитаются (они уже уменьшили долг).
--   5. fn_payment_split: назначение «(часткове) погашення заборгованості»,
--      note — записать платёж одной строкой без накладной.
-- Колонки функций не меняются: CREATE OR REPLACE, права сохраняются.
-- У поставщиков без pay_fixed_amount всё работает как раньше.
--
-- Запускать ОДИН раз под admin (обычно через db/apply_pay_fixed.ps1):
--   psql -U admin -d settlements -f db/migrations/011_pay_fixed.sql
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
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '010_due_from_received') THEN
    RAISE EXCEPTION 'Сначала примените 010_due_from_received (db/apply_due_received.ps1)';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '011_pay_fixed') THEN
    RAISE EXCEPTION 'Миграция 011_pay_fixed уже применена, повторять не нужно';
  END IF;
END $$;

-- ---------------------------------------------------------------------
-- 1. Колонка
-- ---------------------------------------------------------------------
ALTER TABLE suppliers ADD COLUMN pay_fixed_amount numeric(12,2)
  CHECK (pay_fixed_amount IS NULL OR pay_fixed_amount > 0);
COMMENT ON COLUMN suppliers.pay_fixed_amount IS
  'Фиксированная сумма одной платёжки (только без отсрочки): при долге ≥ pay_threshold платить её, не больше долга (011)';

-- ---------------------------------------------------------------------
-- 2. «Что оплатить»
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION v_to_pay(p_date date DEFAULT current_date)
RETURNS TABLE (
  supplier_id     int,
  supplier        text,
  edrpou          text,
  iban            text,
  no_iban         boolean,
  invoice_id      int,
  number          text,
  invoice_date    date,
  due_date        date,
  balance         numeric,
  status          text,
  reason          text,
  pay_until       date,
  supplier_debt   numeric,
  to_pay_supplier numeric,
  grand_total     numeric
)
LANGUAGE sql STABLE AS $$
  WITH horizon AS (
    SELECT fn_next_pay_day(p_date) AS pay_until
  ), lines AS (
    SELECT vi.supplier_id, s.name AS supplier, s.edrpou, s.iban,
           (s.iban IS NULL OR btrim(s.iban) = '') AS no_iban,
           vi.id AS invoice_id, vi.number, vi.invoice_date, vi.due_date,
           vi.balance, vi.status,
           CASE
             WHEN vi.status = 'ПРОСРОЧЕНА'                     THEN 'ПРОСРОЧЕНА'
             WHEN vi.due_date IS NOT NULL                      THEN 'срок'
             ELSE 'порог'
           END AS reason,
           h.pay_until,
           sb.debt AS supplier_debt
      FROM v_invoices vi
      JOIN suppliers s           ON s.id = vi.supplier_id
      JOIN v_supplier_balance sb ON sb.supplier_id = vi.supplier_id
      CROSS JOIN horizon h
     WHERE vi.doc_type = 'приход'
       AND vi.pay_type = 'долг'
       AND vi.status IN ('к оплате', 'частично', 'ПРОСРОЧЕНА')
       AND sb.debt > 0.005
       AND (
             (vi.due_date IS NOT NULL AND vi.due_date <= h.pay_until)
          OR (vi.due_date IS NULL AND sb.pay_flag = 'ПЛАТИТЬ')
           )
  ), per_supplier AS (
    SELECT l.*,
           CASE WHEN l.reason = 'порог' AND sf.pay_fixed_amount IS NOT NULL
                THEN least(sf.pay_fixed_amount, l.supplier_debt)   -- фиксированная сумма (011)
                ELSE least(sum(l.balance) OVER (PARTITION BY l.supplier_id), l.supplier_debt)
           END AS to_pay_supplier
      FROM lines l
      JOIN suppliers sf ON sf.id = l.supplier_id
  )
  SELECT ps.supplier_id, ps.supplier, ps.edrpou, ps.iban, ps.no_iban,
         ps.invoice_id, ps.number, ps.invoice_date, ps.due_date,
         ps.balance, ps.status, ps.reason, ps.pay_until,
         ps.supplier_debt, ps.to_pay_supplier,
         (SELECT sum(t.v) FROM (SELECT DISTINCT ON (x.supplier_id) x.to_pay_supplier AS v
                                  FROM per_supplier x ORDER BY x.supplier_id) t) AS grand_total
    FROM per_supplier ps
   ORDER BY ps.supplier, ps.invoice_date, ps.number;
$$;

-- ---------------------------------------------------------------------
-- 3. Проверка подбора платежей
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_payment_audit(p_date date DEFAULT current_date)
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
           (l.supplier_id IS NOT NULL AND s.delay_days IS NULL
            AND s.pay_fixed_amount IS NOT NULL) AS fixed,         -- фиксированная сумма (011)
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
                 CASE WHEN c.fixed THEN
                   'Фиксированная сумма одной платёжкой: платить ' || c.to_pay || ' из долга ' || c.supplier_debt
                   || CASE WHEN c.supplier_debt - c.to_pay > 0.005
                           THEN ', остаток ' || (c.supplier_debt - c.to_pay) || ' ждёт следующих дней проплат' ELSE '' END
                   || ' (правило «Оплата фиксированной суммой», это НЕ ошибка базы)'
                 WHEN c.cut > 0.005 THEN
                   'Долг ' || c.supplier_debt || ' меньше суммы накладных ' || c.invoices_sum
                   || ' на ' || c.cut || ', платить = долг ' || c.to_pay || ' (это НЕ ошибка базы)'
                 ELSE 'Платить = сумма накладных ' || c.to_pay END
             END,
             CASE WHEN c.open_returns > 0.005 THEN
               'Незачтённые возвраты ' || c.open_returns || ': ' || c.returns_txt END,
             CASE WHEN c.unlinked_paid > 0.005 THEN 'Платежи без накладной ' || c.unlinked_paid END,
             CASE WHEN c.overpaid > 0.005 THEN 'Переплата по накладным ' || c.overpaid END,
             CASE WHEN c.row_type = 'к оплате' AND NOT c.fixed AND c.cut > 0.005 AND c.not_due > 0.005 THEN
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

-- ---------------------------------------------------------------------
-- 4. Разбивка по накладным
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_payment_split_lines(p_date date DEFAULT current_date)
RETURNS TABLE (
  supplier_id      int,
  supplier         text,
  delivery_date    date,      -- дата поставки = received_date, иначе invoice_date
  pay_no           int,       -- номер платёжки в списке (1, 2, …); пусто — платить не нужно
  invoice_id       int,
  number           text,
  invoice_date     date,
  due_date         date,
  status           text,
  balance          numeric,   -- остаток накладной
  returns_deducted numeric,   -- вычтено возвратов из этой накладной
  return_ids       int[],     -- id этих возвратов: привязать к накладной при записи платежа
  return_numbers   text,      -- их номера
  pay_amount       numeric,   -- платим по накладной в этой платёжке (уже за вычетом возвратов)
  partial          boolean,   -- 0 < pay_amount < остаток за вычетом возвратов: часткова оплата
  check_status     text       -- из fn_payment_audit по поставщику
)
LANGUAGE sql STABLE AS $$
  WITH tp AS (
    SELECT * FROM v_to_pay(p_date)
  ), au AS (
    SELECT a.supplier_id, a.to_pay_new, a.check_status
      FROM fn_payment_audit(p_date) a
     WHERE a.row_type = 'к оплате'
  ), busy AS (
    -- накладные, уже стоящие в платёжках в работе: в новые не включать
    SELECT DISTINCT pm.invoice_id
      FROM payments pm
     WHERE pm.invoice_id IS NOT NULL
       AND pm.status IN ('черновик', 'создан в Приват24', 'подписан')
  ), l AS (
    SELECT tp.supplier_id, tp.supplier, tp.invoice_id, tp.number, tp.invoice_date,
           coalesce(vi.received_date, tp.invoice_date) AS delivery_date,
           tp.due_date, tp.status, tp.balance,
           au.to_pay_new, au.check_status,
           (tp.reason = 'порог' AND sx.pay_fixed_amount IS NOT NULL) AS fixed   -- одна платёжка (011)
      FROM tp
      JOIN au            ON au.supplier_id = tp.supplier_id
      JOIN v_invoices vi ON vi.id = tp.invoice_id
      JOIN suppliers sx  ON sx.id = tp.supplier_id
     WHERE tp.invoice_id NOT IN (SELECT b.invoice_id FROM busy b)
  ), ret AS (
    -- незачтённые возвраты «в долг»
    SELECT r.id, r.supplier_id, r.number, r.total,
           coalesce(r.received_date, r.invoice_date) AS rdate
      FROM v_invoices r
     WHERE r.doc_type = 'возврат' AND r.pay_type = 'долг'
       AND r.applied_to_invoice_id IS NULL AND r.total > 0
  ), pick AS (
    -- ближайшая по дате поставки накладная из списка, которая вмещает возврат
    SELECT DISTINCT ON (r.id) r.id AS return_id, r.number AS return_number, r.total AS return_total,
           l.invoice_id
      FROM ret r
      JOIN l ON l.supplier_id = r.supplier_id AND l.balance >= r.total - 0.005
            AND NOT l.fixed      -- фиксированная сумма: возвраты уже уменьшили долг (011)
     ORDER BY r.id, abs(l.delivery_date - r.rdate), l.delivery_date DESC, l.invoice_id DESC
  ), rsum AS (
    SELECT p.invoice_id,
           sum(p.return_total) AS returns_deducted,
           array_agg(p.return_id ORDER BY p.return_id) AS return_ids,
           string_agg(p.return_number, ', ' ORDER BY p.return_id) AS return_numbers
      FROM pick p
     GROUP BY p.invoice_id
  ), l2 AS (
    SELECT l.*,
           coalesce(rs.returns_deducted, 0) AS returns_deducted,
           rs.return_ids, rs.return_numbers,
           greatest(l.balance - coalesce(rs.returns_deducted, 0), 0) AS due_now
      FROM l LEFT JOIN rsum rs ON rs.invoice_id = l.invoice_id
  ), alloc AS (
    -- Деньги поставщика (to_pay_new) раскладываются с самой поздней поставки
    -- назад: если долг меньше суммы накладных (платежи без номера и т.п.),
    -- непокрытыми остаются самые старые накладные.
    SELECT l2.*,
           coalesce(sum(l2.due_now) OVER (PARTITION BY l2.supplier_id
                                          ORDER BY l2.delivery_date DESC, l2.invoice_date DESC, l2.number DESC, l2.invoice_id DESC
                                          ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS newer_sum
      FROM l2
  ), amt AS (
    SELECT a.*, round(greatest(0, least(a.due_now, a.to_pay_new - a.newer_sum)), 2) AS pay_amount
      FROM alloc a
  )
  SELECT m.supplier_id, m.supplier, m.delivery_date,
         CASE WHEN m.pay_amount > 0 THEN
           dense_rank() OVER (PARTITION BY (m.pay_amount > 0)
                              ORDER BY m.supplier, m.supplier_id,
                                       CASE WHEN NOT m.fixed THEN m.delivery_date END)::int END AS pay_no,
         m.invoice_id, m.number, m.invoice_date, m.due_date, m.status, m.balance,
         m.returns_deducted, m.return_ids, m.return_numbers,
         m.pay_amount,
         m.pay_amount > 0 AND m.pay_amount < m.due_now AS partial,
         m.check_status
    FROM amt m
   ORDER BY m.supplier, m.supplier_id, m.delivery_date, m.invoice_date, m.number;
$$;

-- ---------------------------------------------------------------------
-- 5. Платёжки
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_payment_split(p_date date DEFAULT current_date)
RETURNS TABLE (
  row_type         text,      -- 'ИТОГО' | 'платёжка'
  pay_no           int,       -- номер в списке; в ИТОГО — число платёжек
  supplier_id      int,
  supplier         text,      -- в ИТОГО — дата и число поставщиков
  delivery_date    date,
  invoices         int,       -- накладных в платёжке (в ИТОГО — всего)
  numbers          text,      -- номера накладных через запятую
  invoices_sum     numeric,   -- сумма остатков этих накладных
  returns_deducted numeric,   -- вычтено возвратов
  return_numbers   text,      -- номера вычтенных возвратов
  amount           numeric,   -- SUMMA платёжки (в ИТОГО — итог файла)
  vat              numeric,   -- ПДВ = amount × 20 / 120; пусто у неплательщика ПДВ
  overdue          boolean,   -- есть просроченная накладная
  check_status     text,      -- из fn_payment_audit; в ИТОГО — сверка итога
  purpose          text,      -- готовое N_P; пусто — составить по note
  purpose_len      int,
  note             text       -- что сделать руками (особый формат, длинно, возвраты …)
)
LANGUAGE sql STABLE AS $$
  WITH ln AS (
    SELECT l.*, vi.is_opening, s.goods_group, s.vat_payer,
           (l.due_date IS NULL AND s.pay_fixed_amount IS NOT NULL) AS fixed,   -- одна платёжка (011)
           sb.debt AS supplier_debt,
           EXISTS (SELECT 1 FROM rules r
                    WHERE r.active AND r.supplier_id = l.supplier_id
                      AND r.title = 'Назначение платежа') AS own_format
      FROM fn_payment_split_lines(p_date) l
      JOIN v_invoices vi ON vi.id = l.invoice_id
      JOIN suppliers s   ON s.id = l.supplier_id
      JOIN v_supplier_balance sb ON sb.supplier_id = l.supplier_id
  ), pl AS (
    SELECT * FROM ln WHERE ln.pay_no IS NOT NULL
  ), g AS (
    SELECT pl.pay_no,
           min(pl.supplier_id) AS supplier_id,
           min(pl.supplier) AS supplier,
           min(pl.delivery_date) AS delivery_date,
           count(*)::int AS invoices,
           string_agg(pl.number, ', ' ORDER BY pl.invoice_date, pl.number) AS numbers,
           sum(pl.balance) AS invoices_sum,
           sum(pl.returns_deducted) AS returns_deducted,
           string_agg(pl.return_numbers, ', ' ORDER BY pl.invoice_date, pl.number) AS return_numbers,
           sum(pl.pay_amount) AS amount,
           bool_or(pl.status = 'ПРОСРОЧЕНА') AS overdue,
           min(pl.check_status) AS check_status,
           min(pl.goods_group) AS goods_group,
           bool_and(pl.vat_payer) AS vat_payer,
           bool_or(pl.own_format) AS own_format,
           bool_or(pl.is_opening) AS has_opening,
           bool_or(pl.fixed) AS fixed,
           min(pl.supplier_debt) AS supplier_debt,
           count(*) FILTER (WHERE NOT pl.partial AND NOT pl.is_opening) AS n_full,
           string_agg('№' || pl.number, ', ' ORDER BY pl.invoice_date, pl.number)
             FILTER (WHERE NOT pl.partial AND NOT pl.is_opening) AS list_full,
           string_agg('часткова оплата накладної №' || pl.number, '; ' ORDER BY pl.invoice_date, pl.number)
             FILTER (WHERE pl.partial AND NOT pl.is_opening) AS list_partial,
           string_agg(CASE WHEN pl.partial THEN 'часткове погашення заборгованості'
                           ELSE 'погашення заборгованості' END, '; ')
             FILTER (WHERE pl.is_opening) AS list_opening
      FROM pl
     GROUP BY pl.pay_no
  ), p AS (
    SELECT g.*,
           CASE WHEN g.vat_payer THEN round(g.amount * 20 / 120, 2) END AS vat,
           CASE WHEN g.vat_payer
                THEN 'у т.ч. ПДВ 20% ' || replace(to_char(round(g.amount * 20 / 120, 2), 'FM999999990.00'), '.', ',') || ' грн'
                ELSE 'без ПДВ' END AS vat_txt
      FROM g
  ), txt AS (
    SELECT p.*,
           CASE WHEN p.fixed THEN
             'Оплата за ' || p.goods_group || ' '
             || CASE WHEN p.amount < p.supplier_debt - 0.005 THEN 'часткове ' ELSE '' END
             || 'погашення заборгованості, ' || p.vat_txt
           ELSE
           'Оплата за ' || p.goods_group || ' ' || concat_ws('; ',
             CASE WHEN p.n_full > 0 THEN
               'згідно накладн' || CASE WHEN p.n_full = 1 THEN 'ої ' ELSE 'их ' END || p.list_full END,
             p.list_partial, p.list_opening) || ', ' || p.vat_txt
           END AS purpose_full
      FROM p
  ), fin AS (
    SELECT t.*,
           CASE WHEN t.goods_group IS NULL OR t.own_format OR length(t.purpose_full) > 420 THEN NULL
                ELSE t.purpose_full END AS purpose_ok
      FROM txt t
  ), rows AS (
    SELECT 'платёжка'::text AS row_type, f.pay_no, f.supplier_id, f.supplier, f.delivery_date,
           f.invoices, f.numbers, f.invoices_sum, f.returns_deducted, f.return_numbers,
           f.amount, f.vat, f.overdue, f.check_status,
           f.purpose_ok AS purpose, length(f.purpose_ok) AS purpose_len,
           concat_ws('. ',
             CASE WHEN f.goods_group IS NULL THEN 'Нет группы товара (suppliers.goods_group): спросить, в файл не включать' END,
             CASE WHEN f.own_format THEN 'Особый формат назначения: правило «Назначение платежа» поставщика, номера накладных: ' || f.numbers END,
             CASE WHEN f.goods_group IS NOT NULL AND NOT f.own_format AND f.purpose_ok IS NULL THEN
               'Назначение длиннее 420 знаков (' || length(f.purpose_full) || '): разбить платёжку на две по накладным' END,
             CASE WHEN f.returns_deducted > 0.005 THEN
               'Вычтены возвраты ' || f.return_numbers || ' на ' || f.returns_deducted
               || ': при записи платежа привязать их к накладным (return_ids в fn_payment_split_lines)' END,
             CASE WHEN f.fixed THEN
               'Фиксированная сумма одной платёжкой (правило «Оплата фиксированной суммой»): платёж записать ОДНОЙ строкой без накладной (invoice_id пусто), долг после оплаты '
               || (f.supplier_debt - f.amount) END,
             CASE WHEN f.has_opening AND NOT f.fixed THEN 'Есть начальный долг: назначение «погашення заборгованості» показать заказчику' END,
             CASE WHEN NOT f.fixed AND f.amount < f.invoices_sum - f.returns_deducted - 0.005 THEN
               'Платёжка меньше накладных за вычетом возвратов на ' || (f.invoices_sum - f.returns_deducted - f.amount)
               || ': долг поставщика меньше (см. explanation fn_payment_audit)' END
           ) AS note
      FROM fin f
  ), au AS (
    SELECT a.to_pay_new FROM fn_payment_audit(p_date) a WHERE a.row_type = 'ИТОГО'
  ), cov AS (
    -- накладные без платежа; возвраты, привязанные к ним, тоже надо привязать
    SELECT count(*) AS n, coalesce(sum(ln.balance), 0) AS s,
           count(*) FILTER (WHERE ln.returns_deducted > 0) AS n_ret
      FROM ln WHERE ln.pay_no IS NULL AND NOT ln.fixed   -- у фиксированной суммы это норма (011)
  ), rall AS (
    SELECT coalesce(sum(ln.returns_deducted), 0) AS deducted FROM ln
  ), rleft AS (
    -- незачтённые возвраты, которые вычесть не удалось (больше любой накладной в списке)
    SELECT count(*) AS n, coalesce(sum(r.total), 0) AS s,
           string_agg(r.number, ', ' ORDER BY r.id) AS nums
      FROM v_invoices r
     WHERE r.doc_type = 'возврат' AND r.pay_type = 'долг' AND r.applied_to_invoice_id IS NULL
       AND r.total > 0
       AND r.supplier_id IN (SELECT ln.supplier_id FROM ln WHERE NOT ln.fixed)
       AND NOT EXISTS (SELECT 1 FROM ln WHERE r.id = ANY (ln.return_ids))
  ), tot AS (
    SELECT (SELECT au.to_pay_new FROM au) AS to_pay_new,
           coalesce((SELECT sum(x.amount) FROM rows x), 0) AS amount,
           (SELECT rall.deducted FROM rall) AS deducted
  )
  SELECT r.row_type, r.pay_no, r.supplier_id, r.supplier, r.delivery_date, r.invoices, r.numbers,
         r.invoices_sum, r.returns_deducted, r.return_numbers, r.amount, r.vat, r.overdue,
         r.check_status, r.purpose, r.purpose_len, r.note
    FROM (
      SELECT 'ИТОГО'::text AS row_type,
             count(*)::int AS pay_no,
             NULL::int AS supplier_id,
             'на ' || to_char(p_date, 'DD.MM.YYYY') || ': поставщиков ' || count(DISTINCT x.supplier_id) AS supplier,
             NULL::date AS delivery_date,
             coalesce(sum(x.invoices), 0)::int AS invoices,
             NULL::text AS numbers,
             coalesce(sum(x.invoices_sum), 0) AS invoices_sum,
             (SELECT tot.deducted FROM tot) AS returns_deducted,
             NULL::text AS return_numbers,
             coalesce(sum(x.amount), 0) AS amount,
             sum(x.vat) AS vat,
             bool_or(x.overdue) AS overdue,
             CASE WHEN (SELECT tot.amount > coalesce(tot.to_pay_new, 0) + 0.005
                            OR coalesce(tot.to_pay_new, 0) - tot.amount > tot.deducted + 0.005 FROM tot)
                    OR count(*) FILTER (WHERE x.check_status = 'ПРОВЕРИТЬ') > 0
                  THEN 'ПРОВЕРИТЬ' ELSE 'OK' END AS check_status,
             NULL::text AS purpose, NULL::int AS purpose_len,
             concat_ws('. ',
               'Платёжек ' || count(*) || ' (поставщик + дата поставки), поставщиков ' || count(DISTINCT x.supplier_id)
                 || ', накладных ' || coalesce(sum(x.invoices), 0) || ', итог ' || coalesce(sum(x.amount), 0),
               (SELECT CASE
                  WHEN tot.amount > coalesce(tot.to_pay_new, 0) + 0.005
                    OR coalesce(tot.to_pay_new, 0) - tot.amount > tot.deducted + 0.005 THEN
                    'Итог НЕ сходится с fn_payment_audit (to_pay_new ' || coalesce(tot.to_pay_new, 0)
                    || ', вычтено возвратов ' || tot.deducted || '): ошибка, сообщить'
                  WHEN coalesce(tot.to_pay_new, 0) - tot.amount > 0.005 THEN
                    'fn_payment_audit to_pay_new ' || tot.to_pay_new || ' − итог ' || tot.amount
                    || ' = ' || (tot.to_pay_new - tot.amount) || ': вычтенные возвраты'
                  ELSE 'Итог совпадает с fn_payment_audit (to_pay_new)' END FROM tot),
               CASE WHEN (SELECT tot.deducted FROM tot) > 0.005 THEN
                 'Вычтено возвратов ' || (SELECT tot.deducted FROM tot)
                 || ': при записи платежей привязать каждый к его накладной (return_ids в fn_payment_split_lines)' END,
               CASE WHEN (SELECT cov.n FROM cov) > 0 THEN
                 'Накладных без платежа (покрыты платежами без номера и т.п.): ' || (SELECT cov.n FROM cov)
                 || ' на ' || (SELECT cov.s FROM cov) END,
               CASE WHEN (SELECT rleft.n FROM rleft) > 0 THEN
                 'Не вычтены возвраты (больше любой накладной в списке): ' || (SELECT rleft.nums FROM rleft)
                 || ' на ' || (SELECT rleft.s FROM rleft) || ' — сказать заказчику' END,
               CASE WHEN count(*) FILTER (WHERE x.check_status = 'ПРОВЕРИТЬ') > 0 THEN
                 'Платёжек «ПРОВЕРИТЬ»: ' || count(*) FILTER (WHERE x.check_status = 'ПРОВЕРИТЬ') END,
               CASE WHEN count(*) FILTER (WHERE x.purpose IS NULL) > 0 THEN
                 'Без готового назначения (см. note): ' || count(*) FILTER (WHERE x.purpose IS NULL) END
             ) AS note,
             0 AS sort_group
        FROM rows x
      UNION ALL
      SELECT x.row_type, x.pay_no, x.supplier_id, x.supplier, x.delivery_date, x.invoices, x.numbers,
             x.invoices_sum, x.returns_deducted, x.return_numbers, x.amount, x.vat, x.overdue,
             x.check_status, x.purpose, x.purpose_len, x.note,
             1 AS sort_group
        FROM rows x
    ) r
   ORDER BY r.sort_group, r.pay_no;
$$;

INSERT INTO schema_migrations (version) VALUES ('011_pay_fixed');

COMMIT;
