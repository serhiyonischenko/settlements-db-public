-- =====================================================================
-- 013_returns_same_day.sql — к какой накладной вычитать возврат
-- (решение Сергія 08.12.2026, аудит правил, ТЗ v1.28).
--
-- 1. fn_payment_split_lines: незачтённый возврат вычитается из накладной
--    ТОГО ЖЕ дня прихода (received_date, иначе invoice_date), если она есть
--    в списке к оплате и вмещает возврат; иначе — из следующей неоплаченной
--    накладной (поставка позже возврата, по порядку дат); такой нет — из
--    ближайшей более ранней. Раньше — просто ближайшая по дате.
-- 2. fn_payment_split: в назначении платёжки — «(за вирахуванням повернення
--    №… на … грн)»; в note — если возврат вычтен не из накладной своего дня
--    (сказать заказчику).
-- Колонки функций не меняются: CREATE OR REPLACE, права сохраняются.
--
-- Запускать под admin (обычно через db/apply_returns_same_day.ps1):
--   psql -U admin -d settlements -f db/migrations/013_returns_same_day.sql
-- Одна транзакция: при ошибке ничего не меняется. Повтор безопасен.
-- =====================================================================
\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

DO $$
BEGIN
  IF current_user <> 'admin' THEN
    RAISE EXCEPTION 'Запускайте миграцию под ролью admin (сейчас: %)', current_user;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '012_to_pay_fifo') THEN
    RAISE EXCEPTION 'Сначала примените 012_to_pay_fifo (db/apply_to_pay_fifo.ps1)';
  END IF;
END $$;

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
    -- 013 (Owner 08.12.2026): возврат вычитается из накладной ТОГО ЖЕ дня прихода,
    -- если она есть в списке к оплате и вмещает возврат; иначе — из следующей
    -- неоплаченной накладной (поставка позже возврата, по порядку дат); такой нет —
    -- из ближайшей более ранней. О «не своём дне» fn_payment_split пишет в note.
    SELECT DISTINCT ON (r.id) r.id AS return_id, r.number AS return_number, r.total AS return_total,
           l.invoice_id
      FROM ret r
      JOIN l ON l.supplier_id = r.supplier_id AND l.balance >= r.total - 0.005
            AND NOT l.fixed      -- фиксированная сумма: возвраты уже уменьшили долг (011)
     ORDER BY r.id,
              (l.delivery_date = r.rdate) DESC,
              (l.delivery_date > r.rdate) DESC,
              CASE WHEN l.delivery_date > r.rdate THEN l.delivery_date END ASC,
              l.delivery_date DESC, l.invoice_id DESC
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
           EXISTS (SELECT 1 FROM v_invoices rr
                    WHERE rr.id = ANY (l.return_ids)
                      AND coalesce(rr.received_date, rr.invoice_date) <> l.delivery_date) AS ret_other_day,   -- 013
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
           bool_or(pl.ret_other_day) AS ret_other_day,                                                   -- 013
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
                ELSE 'без ПДВ' END AS vat_txt,
           -- 013: в назначении — какие возвраты вычтены (Owner 08.12.2026)
           CASE WHEN g.returns_deducted > 0.005 AND NOT g.fixed THEN
             ' (за вирахуванням повернен' || CASE WHEN position(', ' in g.return_numbers) > 0 THEN 'ь' ELSE 'ня' END
             || ' №' || replace(g.return_numbers, ', ', ', №') || ' на '
             || replace(to_char(g.returns_deducted, 'FM999999990.00'), '.', ',') || ' грн)'
           ELSE '' END AS ret_txt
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
             p.list_partial, p.list_opening) || p.ret_txt || ', ' || p.vat_txt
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
             CASE WHEN f.ret_other_day THEN
               'Возврат ' || f.return_numbers || ' вычтен НЕ из накладной своего дня прихода (её нет в оплате сегодня или она меньше возврата): сказать заказчику' END,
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

INSERT INTO schema_migrations (version) VALUES ('013_returns_same_day') ON CONFLICT DO NOTHING;

COMMIT;
