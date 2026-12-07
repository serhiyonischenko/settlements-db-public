-- 012_to_pay_fifo (04.12.2026)
-- «Что оплатить»: платежи без накладной (invoice_id пусто) покрывают САМЫЕ СТАРЫЕ
-- накладные (FIFO). Поэтому к оплате у поставщика не больше, чем
--   долг − остаток накладных с более поздним сроком (+ незачтённые возвраты,
--   их вычитает fn_payment_split_lines).
-- Why: a payment without an invoice reference had closed the opening debt and part
-- of later deliveries, but the view still proposed paying the full debt instead
-- of the amount actually due by terms.
\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

CREATE OR REPLACE FUNCTION public.v_to_pay(p_date date DEFAULT CURRENT_DATE)
 RETURNS TABLE(supplier_id integer, supplier text, edrpou text, iban text, no_iban boolean, invoice_id integer, number text, invoice_date date, due_date date, balance numeric, status text, reason text, pay_until date, supplier_debt numeric, to_pay_supplier numeric, grand_total numeric)
 LANGUAGE sql
 STABLE
AS $function$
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
  ), nd AS (
    -- открытые накладные с более поздним сроком: долг их включает, платить их не сейчас (012)
    SELECT vi.supplier_id, sum(vi.balance) AS not_due
      FROM v_invoices vi CROSS JOIN horizon h
     WHERE vi.doc_type = 'приход' AND vi.pay_type = 'долг'
       AND vi.balance > 0.005 AND vi.due_date > h.pay_until
     GROUP BY vi.supplier_id
  ), rt AS (
    -- незачтённые возвраты уменьшили долг, но их вычитает fn_payment_split_lines (012)
    SELECT r.supplier_id, sum(r.total) AS open_returns
      FROM v_invoices r
     WHERE r.doc_type = 'возврат' AND r.pay_type = 'долг'
       AND r.applied_to_invoice_id IS NULL AND r.total > 0
     GROUP BY r.supplier_id
  ), per_supplier AS (
    SELECT l.*,
           CASE WHEN l.reason = 'порог' AND sf.pay_fixed_amount IS NOT NULL
                THEN least(sf.pay_fixed_amount, l.supplier_debt)   -- фиксированная сумма (011)
                ELSE least(sum(l.balance) OVER (PARTITION BY l.supplier_id), l.supplier_debt,
                           -- платежи без накладной покрывают самые старые накладные (012)
                           greatest(l.supplier_debt - coalesce(nd.not_due, 0) + coalesce(rt.open_returns, 0), 0))
           END AS to_pay_supplier
      FROM lines l
      JOIN suppliers sf ON sf.id = l.supplier_id
      LEFT JOIN nd ON nd.supplier_id = l.supplier_id
      LEFT JOIN rt ON rt.supplier_id = l.supplier_id
  ), pos AS (
    SELECT * FROM per_supplier x WHERE x.to_pay_supplier > 0.005   -- всё покрыто — не в списке (012)
  )
  SELECT ps.supplier_id, ps.supplier, ps.edrpou, ps.iban, ps.no_iban,
         ps.invoice_id, ps.number, ps.invoice_date, ps.due_date,
         ps.balance, ps.status, ps.reason, ps.pay_until,
         ps.supplier_debt, ps.to_pay_supplier,
         (SELECT sum(t.v) FROM (SELECT DISTINCT ON (x.supplier_id) x.to_pay_supplier AS v
                                  FROM pos x ORDER BY x.supplier_id) t) AS grand_total
    FROM pos ps
   ORDER BY ps.supplier, ps.invoice_date, ps.number;
$function$;

-- fn_payment_audit: пояснение «платить = долг» → «долг − накладные с более поздним сроком»
DO $$
DECLARE d text;
BEGIN
  d := pg_get_functiondef('public.fn_payment_audit(date)'::regprocedure);
  d := replace(d,
    $q$'Долг ' || c.supplier_debt || ' меньше суммы накладных ' || c.invoices_sum
                   || ' на ' || c.cut || ', платить = долг ' || c.to_pay || ' (это НЕ ошибка базы)'$q$,
    $q$'Долг ' || c.supplier_debt || ' меньше суммы накладных ' || c.invoices_sum
                   || ' на ' || c.cut || ': платежи без накладной/возвраты покрывают самые старые накладные, платить '
                   || c.to_pay || CASE WHEN c.not_due > 0.005 THEN ' = долг − накладные с более поздним сроком ' || c.not_due
                                       ELSE ' = долг' END || ' (это НЕ ошибка базы)'$q$);
  IF position('самые старые накладные' in d) = 0 THEN
    RAISE EXCEPTION '012: текст fn_payment_audit не найден, замена не сделана';
  END IF;
  EXECUTE d;
END $$;

INSERT INTO schema_migrations(version) VALUES ('012_to_pay_fifo') ON CONFLICT DO NOTHING;

COMMIT;
