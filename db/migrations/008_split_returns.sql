-- =====================================================================
-- 008_split_returns.sql — платёжки: возвраты вычитаются из ближайшей
-- накладной, в назначении только номера накладных (решение заказчика
-- 01.12.2026, ТЗ v1.11 п. 6.7).
--
-- Что меняется в fn_payment_split_lines / fn_payment_split (миграция 007):
--   1. Незачтённый возврат поставщика (applied_to_invoice_id пусто)
--      вычитается из БЛИЖАЙШЕЙ по дате поставки накладной этого поставщика
--      в списке к оплате, у которой остаток не меньше возврата (при равенстве —
--      из более поздней). Новые колонки: returns_deducted, return_ids,
--      return_numbers; pay_amount — уже за вычетом. При записи платежей
--      Claude в той же транзакции привязывает каждый такой возврат к его
--      накладной (UPDATE invoices SET applied_to_invoice_id = …).
--      Возврат больше любой накладной из списка не вычитается (note ИТОГО).
--   2. Назначение — только номера накладных, без дат:
--      «Оплата за <группа> згідно накладних №A, №B, у т.ч. ПДВ 20% … грн»;
--      «часткова оплата накладної №C».
--   3. ИТОГО: amount ≤ to_pay_new из fn_payment_audit, разница — только
--      вычтенные возвраты; иначе ПРОВЕРИТЬ.
-- Колонки функций меняются, поэтому обе пересоздаются (DROP + CREATE),
-- права выдаются заново. Таблицы не меняются.
-- Правила — db/seed/014_rules_split_returns_seed.sql.
--
-- Запускать ОДИН раз под admin (обычно через db/apply_split_returns.ps1):
--   psql -U admin -d settlements -f db/migrations/008_split_returns.sql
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
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '007_payment_split') THEN
    RAISE EXCEPTION 'Сначала примените 007_payment_split (db/apply_split.ps1)';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '008_split_returns') THEN
    RAISE EXCEPTION 'Миграция 008_split_returns уже применена, повторять не нужно';
  END IF;
END $$;

DROP FUNCTION fn_payment_split(date);
DROP FUNCTION fn_payment_split_lines(date);

-- ---------------------------------------------------------------------
-- 1. Разбивка по накладным (с вычетом возвратов)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_payment_split_lines(p_date date DEFAULT current_date)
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
           au.to_pay_new, au.check_status
      FROM tp
      JOIN au            ON au.supplier_id = tp.supplier_id
      JOIN v_invoices vi ON vi.id = tp.invoice_id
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
                              ORDER BY m.supplier, m.supplier_id, m.delivery_date)::int END AS pay_no,
         m.invoice_id, m.number, m.invoice_date, m.due_date, m.status, m.balance,
         m.returns_deducted, m.return_ids, m.return_numbers,
         m.pay_amount,
         m.pay_amount > 0 AND m.pay_amount < m.due_now AS partial,
         m.check_status
    FROM amt m
   ORDER BY m.supplier, m.supplier_id, m.delivery_date, m.invoice_date, m.number;
$$;

-- ---------------------------------------------------------------------
-- 2. Платёжки: одна строка = одна платёжка (поставщик + дата поставки)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_payment_split(p_date date DEFAULT current_date)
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
           EXISTS (SELECT 1 FROM rules r
                    WHERE r.active AND r.supplier_id = l.supplier_id
                      AND r.title = 'Назначение платежа') AS own_format
      FROM fn_payment_split_lines(p_date) l
      JOIN v_invoices vi ON vi.id = l.invoice_id
      JOIN suppliers s   ON s.id = l.supplier_id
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
           'Оплата за ' || p.goods_group || ' ' || concat_ws('; ',
             CASE WHEN p.n_full > 0 THEN
               'згідно накладн' || CASE WHEN p.n_full = 1 THEN 'ої ' ELSE 'их ' END || p.list_full END,
             p.list_partial, p.list_opening) || ', ' || p.vat_txt AS purpose_full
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
             CASE WHEN f.has_opening THEN 'Есть начальный долг: назначение «погашення заборгованості» показать заказчику' END,
             CASE WHEN f.amount < f.invoices_sum - f.returns_deducted - 0.005 THEN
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
      FROM ln WHERE ln.pay_no IS NULL
  ), rall AS (
    SELECT coalesce(sum(ln.returns_deducted), 0) AS deducted FROM ln
  ), rleft AS (
    -- незачтённые возвраты, которые вычесть не удалось (больше любой накладной в списке)
    SELECT count(*) AS n, coalesce(sum(r.total), 0) AS s,
           string_agg(r.number, ', ' ORDER BY r.id) AS nums
      FROM v_invoices r
     WHERE r.doc_type = 'возврат' AND r.pay_type = 'долг' AND r.applied_to_invoice_id IS NULL
       AND r.total > 0
       AND r.supplier_id IN (SELECT ln.supplier_id FROM ln)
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

GRANT EXECUTE ON FUNCTION fn_payment_split_lines(date), fn_payment_split(date) TO claude_rw, viewer_ro;

-- ---------------------------------------------------------------------
-- 3. Проверка прав и самопроверка (ничего не меняет)
-- ---------------------------------------------------------------------
DO $$
DECLARE
  t record;
  a numeric;
BEGIN
  IF NOT has_function_privilege('claude_rw', 'fn_payment_split(date)', 'EXECUTE')
     OR NOT has_function_privilege('viewer_ro', 'fn_payment_split(date)', 'EXECUTE')
     OR NOT has_function_privilege('claude_rw', 'fn_payment_split_lines(date)', 'EXECUTE')
     OR NOT has_function_privilege('viewer_ro', 'fn_payment_split_lines(date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'нет права EXECUTE на fn_payment_split / fn_payment_split_lines';
  END IF;
  -- итог разбивки ≤ to_pay_new проверки, разница — только вычтенные возвраты
  SELECT * INTO t FROM fn_payment_split(current_date) WHERE row_type = 'ИТОГО';
  SELECT x.to_pay_new INTO a FROM fn_payment_audit(current_date) x WHERE x.row_type = 'ИТОГО';
  IF t.amount > a + 0.005 OR a - t.amount > t.returns_deducted + 0.005 THEN
    RAISE EXCEPTION 'итог fn_payment_split (%) не сходится с fn_payment_audit (%)', t.amount, a;
  END IF;
END $$;

INSERT INTO schema_migrations (version) VALUES ('008_split_returns');

COMMIT;
