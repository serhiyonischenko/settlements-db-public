-- =====================================================================
-- acceptance_010.sql — приёмка миграции 010_due_from_received (ТЗ v1.18).
-- Только чтение, можно под claude_rw (через MCP) или admin:
--   psql -U claude_rw -d settlements -f tests/acceptance_010.sql
-- Даты и номера — из ТЗ заказчика 02.12.2026 (проверка на 02.12–04.12.2026).
-- =====================================================================
\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

-- 0. Миграция применена, в v_invoices обе строки заменены (ожидается: true, 0, 2)
SELECT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '010_due_from_received') AS applied,
       (length(d) - length(replace(d, '(i.invoice_date + s.delay_days)', '')))
         / length('(i.invoice_date + s.delay_days)')                                    AS old_left,
       (length(d) - length(replace(d, 'COALESCE(i.received_date, i.invoice_date) + s.delay_days', '')))
         / length('COALESCE(i.received_date, i.invoice_date) + s.delay_days')           AS new_places
  FROM (SELECT pg_get_viewdef('public.v_invoices'::regclass) AS d) x;

-- 1. 7 накладных с приходом 01.12 и отсрочкой 8 дней: срок 09.12.2026
SELECT supplier, number, invoice_date, received_date, due_date, status,
       due_date = DATE '2026-12-09' AS ok
  FROM v_invoices
 WHERE number IN ('8547','8548','УТ846837','УТ846840','УТ846921','ПФ-0024300','224200')
 ORDER BY supplier, number;

-- 2. На пятницу 04.12 эти накладные не попадают в проверку и разбивку (ожидается 0 и 0)
SELECT (SELECT count(*) FROM fn_payment_split_lines('2026-12-04')
         WHERE number IN ('8547','8548','УТ846837','УТ846840','УТ846921','ПФ-0024300','224200')) AS in_split,
       (SELECT count(*) FROM v_to_pay('2026-12-04')
         WHERE number IN ('8547','8548','УТ846837','УТ846840','УТ846921','ПФ-0024300','224200')) AS in_to_pay;

--    Итоги двух функций сходятся (разница = вычтенные возвраты, check_status OK)
SELECT a.suppliers, a.invoices AS audit_invoices, a.to_pay_new AS audit_to_pay_new, a.check_status AS audit_status,
       s.pay_no AS payments, s.invoices AS split_invoices, s.amount AS split_amount,
       s.returns_deducted, a.to_pay_new - s.amount AS diff, s.check_status AS split_status
  FROM fn_payment_audit('2026-12-04') a, fn_payment_split('2026-12-04') s
 WHERE a.row_type = 'ИТОГО' AND s.row_type = 'ИТОГО';

-- 3. Просроченные сейчас; срок изменился только там, где received_date ≠ invoice_date
SELECT count(*) AS overdue, sum(balance) AS overdue_sum FROM v_invoices WHERE status = 'ПРОСРОЧЕНА';
SELECT count(*) AS due_changed,
       count(*) FILTER (WHERE i.received_date IS NULL OR i.received_date = i.invoice_date) AS changed_without_reason,
       count(*) FILTER (WHERE i.received_date < i.invoice_date) AS due_moved_earlier
  FROM invoices i JOIN suppliers s ON s.id = i.supplier_id JOIN v_invoices v ON v.id = i.id
 WHERE v.due_date IS DISTINCT FROM i.invoice_date + s.delay_days;

-- 4. Поставщики без отсрочки (Supplier A, Bakery B): срока нет (ожидается 0)
SELECT count(*) AS with_due_date
  FROM v_invoices v JOIN suppliers s ON s.id = v.supplier_id
 WHERE s.delay_days IS NULL AND v.due_date IS NOT NULL;
