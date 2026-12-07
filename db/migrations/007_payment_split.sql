-- =====================================================================
-- 007_payment_split.sql — платёжки Приват24: одна платёжка на поставщика
-- за каждую дату поставки (решение заказчика 01.12.2026, ТЗ v2.0 п. 6.7).
--
-- Было: одна платёжка на поставщика (все его накладные из списка).
-- Стало: одна платёжка на пару «поставщик + дата поставки»; дата поставки =
-- invoices.received_date (дата прихода), если её нет — invoice_date.
-- Пример: Beer F приходил 26.11 (2 накладные) и 28.11 (2 накладные) —
-- 2 платёжки, в назначении каждой — номера её накладных.
--
-- Что делает (таблицы не меняются, только две новые функции):
--   1. fn_payment_split_lines(дата дня оплаты) — по строке на накладную
--      из v_to_pay: дата поставки, номер платёжки в списке (pay_no), сколько
--      платить по накладной (pay_amount), partial — часткова оплата.
--      Накладные, уже стоящие в платёжках в работе (черновик / создан в
--      Приват24 / подписан), не входят. Деньги поставщика = to_pay_new из
--      fn_payment_audit; раскладываются с самой поздней поставки назад:
--      если долг меньше суммы накладных (возвраты, платежи без номера),
--      непокрытыми (pay_amount = 0, pay_no пусто) остаются самые старые.
--   2. fn_payment_split(дата дня оплаты) — по строке на платёжку: поставщик,
--      дата поставки, номера накладных, сумма, ПДВ, готовое назначение
--      (purpose, до 420 знаков), check_status из fn_payment_audit, note.
--      Первая строка ИТОГО: pay_no = число платёжек, amount = итог;
--      итог обязан совпасть с to_pay_new строки ИТОГО fn_payment_audit,
--      иначе check_status = ПРОВЕРИТЬ.
--   3. права: claude_rw и viewer_ro — EXECUTE на обе функции.
-- Правила — db/seed/013_rules_payment_split_seed.sql.
--
-- Запускать ОДИН раз под admin (обычно через db/apply_split.ps1):
--   psql -U admin -d settlements -f db/migrations/007_payment_split.sql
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
  IF NOT EXISTS (SELECT 1 FROM schema_migrations WHERE version = '006_payment_audit') THEN
    RAISE EXCEPTION 'Сначала примените 006_payment_audit (db/apply_audit.ps1)';
  END IF;
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '007_payment_split') THEN
    RAISE EXCEPTION 'Миграция 007_payment_split уже применена, повторять не нужно';
  END IF;
END $$;

-- ---------------------------------------------------------------------
-- 1. Разбивка по накладным
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_payment_split_lines(p_date date DEFAULT current_date)
RETURNS TABLE (
  supplier_id   int,
  supplier      text,
  delivery_date date,      -- дата поставки = received_date, иначе invoice_date
  pay_no        int,       -- номер платёжки в списке (1, 2, …); пусто — платить не нужно
  invoice_id    int,
  number        text,
  invoice_date  date,
  due_date      date,
  status        text,
  balance       numeric,   -- остаток накладной
  pay_amount    numeric,   -- платим по накладной в этой платёжке
  partial       boolean,   -- 0 < pay_amount < balance: часткова оплата
  check_status  text       -- из fn_payment_audit по поставщику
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
      JOIN au           ON au.supplier_id = tp.supplier_id
      JOIN v_invoices vi ON vi.id = tp.invoice_id
     WHERE tp.invoice_id NOT IN (SELECT b.invoice_id FROM busy b)
  ), alloc AS (
    -- Деньги поставщика (to_pay_new) раскладываются с самой поздней поставки
    -- назад: если долг меньше суммы накладных (возвраты, платежи без номера),
    -- непокрытыми остаются самые старые накладные.
    SELECT l.*,
           coalesce(sum(l.balance) OVER (PARTITION BY l.supplier_id
                                         ORDER BY l.delivery_date DESC, l.invoice_date DESC, l.number DESC, l.invoice_id DESC
                                         ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS newer_sum
      FROM l
  ), amt AS (
    SELECT a.*, round(greatest(0, least(a.balance, a.to_pay_new - a.newer_sum)), 2) AS pay_amount
      FROM alloc a
  )
  SELECT m.supplier_id, m.supplier, m.delivery_date,
         CASE WHEN m.pay_amount > 0 THEN
           dense_rank() OVER (PARTITION BY (m.pay_amount > 0)
                              ORDER BY m.supplier, m.supplier_id, m.delivery_date)::int END AS pay_no,
         m.invoice_id, m.number, m.invoice_date, m.due_date, m.status, m.balance,
         m.pay_amount,
         m.pay_amount > 0 AND m.pay_amount < m.balance AS partial,
         m.check_status
    FROM amt m
   ORDER BY m.supplier, m.supplier_id, m.delivery_date, m.invoice_date, m.number
$$;

-- ---------------------------------------------------------------------
-- 2. Платёжки: одна строка = одна платёжка (поставщик + дата поставки)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_payment_split(p_date date DEFAULT current_date)
RETURNS TABLE (
  row_type      text,      -- 'ИТОГО' | 'платёжка'
  pay_no        int,       -- номер в списке; в ИТОГО — число платёжек
  supplier_id   int,
  supplier      text,      -- в ИТОГО — дата и число поставщиков
  delivery_date date,
  invoices      int,       -- накладных в платёжке (в ИТОГО — всего)
  numbers       text,      -- номера накладных через запятую
  invoices_sum  numeric,   -- сумма остатков этих накладных
  amount        numeric,   -- SUMMA платёжки (в ИТОГО — итог файла)
  vat           numeric,   -- ПДВ = amount × 20 / 120; пусто у неплательщика ПДВ
  overdue       boolean,   -- есть просроченная накладная
  check_status  text,      -- из fn_payment_audit; в ИТОГО — сверка итога
  purpose       text,      -- готовое N_P; пусто — составить по note
  purpose_len   int,
  note          text       -- что сделать руками (особый формат, длинно, начальный долг …)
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
  ), bydate AS (
    -- короткая форма: номера с одной датой накладной — через запятую, дата один раз
    SELECT pl.pay_no, pl.invoice_date,
           string_agg('№' || pl.number, ', ' ORDER BY pl.number) AS nums,
           count(*) AS n
      FROM pl
     WHERE NOT pl.partial AND NOT pl.is_opening
     GROUP BY pl.pay_no, pl.invoice_date
  ), short AS (
    SELECT b.pay_no,
           string_agg(b.nums || ' від ' || to_char(b.invoice_date, 'DD.MM.YYYY'), ', ' ORDER BY b.invoice_date) AS list_short
      FROM bydate b
     GROUP BY b.pay_no
  ), g AS (
    SELECT pl.pay_no,
           min(pl.supplier_id) AS supplier_id,
           min(pl.supplier) AS supplier,
           min(pl.delivery_date) AS delivery_date,
           count(*)::int AS invoices,
           string_agg(pl.number, ', ' ORDER BY pl.invoice_date, pl.number) AS numbers,
           sum(pl.balance) AS invoices_sum,
           sum(pl.pay_amount) AS amount,
           bool_or(pl.status = 'ПРОСРОЧЕНА') AS overdue,
           min(pl.check_status) AS check_status,
           min(pl.goods_group) AS goods_group,
           bool_and(pl.vat_payer) AS vat_payer,
           bool_or(pl.own_format) AS own_format,
           bool_or(pl.is_opening) AS has_opening,
           count(*) FILTER (WHERE NOT pl.partial AND NOT pl.is_opening) AS n_full,
           string_agg('№' || pl.number || ' від ' || to_char(pl.invoice_date, 'DD.MM.YYYY'), ', '
                      ORDER BY pl.invoice_date, pl.number)
             FILTER (WHERE NOT pl.partial AND NOT pl.is_opening) AS list_full,
           string_agg('часткова оплата накладної №' || pl.number || ' від ' || to_char(pl.invoice_date, 'DD.MM.YYYY'), '; '
                      ORDER BY pl.invoice_date, pl.number)
             FILTER (WHERE pl.partial AND NOT pl.is_opening) AS list_partial,
           string_agg(CASE WHEN pl.partial THEN 'часткове погашення заборгованості'
                           ELSE 'погашення заборгованості' END, '; ')
             FILTER (WHERE pl.is_opening) AS list_opening
      FROM pl
     GROUP BY pl.pay_no
  ), p AS (
    SELECT g.*, sh.list_short,
           CASE WHEN g.vat_payer THEN round(g.amount * 20 / 120, 2) END AS vat,
           CASE WHEN g.vat_payer
                THEN 'у т.ч. ПДВ 20% ' || replace(to_char(round(g.amount * 20 / 120, 2), 'FM999999990.00'), '.', ',') || ' грн'
                ELSE 'без ПДВ' END AS vat_txt
      FROM g LEFT JOIN short sh ON sh.pay_no = g.pay_no
  ), txt AS (
    SELECT p.*,
           'Оплата за ' || p.goods_group || ' ' || concat_ws('; ',
             CASE WHEN p.n_full > 0 THEN
               'згідно накладн' || CASE WHEN p.n_full = 1 THEN 'ої ' ELSE 'их ' END || p.list_full END,
             p.list_partial, p.list_opening) || ', ' || p.vat_txt AS purpose_long,
           'Оплата за ' || p.goods_group || ' ' || concat_ws('; ',
             CASE WHEN p.n_full > 0 THEN
               'згідно накладн' || CASE WHEN p.n_full = 1 THEN 'ої ' ELSE 'их ' END || p.list_short END,
             p.list_partial, p.list_opening) || ', ' || p.vat_txt AS purpose_compact
      FROM p
  ), fin AS (
    SELECT t.*,
           CASE WHEN t.goods_group IS NULL OR t.own_format THEN NULL
                WHEN length(t.purpose_long) <= 420 THEN t.purpose_long
                WHEN length(t.purpose_compact) <= 420 THEN t.purpose_compact
           END AS purpose_ok
      FROM txt t
  ), rows AS (
    SELECT 'платёжка'::text AS row_type, f.pay_no, f.supplier_id, f.supplier, f.delivery_date,
           f.invoices, f.numbers, f.invoices_sum, f.amount, f.vat, f.overdue, f.check_status,
           f.purpose_ok AS purpose, length(f.purpose_ok) AS purpose_len,
           concat_ws('. ',
             CASE WHEN f.goods_group IS NULL THEN 'Нет группы товара (suppliers.goods_group): спросить, в файл не включать' END,
             CASE WHEN f.own_format THEN 'Особый формат назначения: правило «Назначение платежа» поставщика, номера накладных: ' || f.numbers END,
             CASE WHEN f.goods_group IS NOT NULL AND NOT f.own_format AND f.purpose_ok IS NULL THEN
               'Назначение длиннее 420 знаков (' || length(f.purpose_compact) || '): разбить платёжку на две по накладным' END,
             CASE WHEN f.goods_group IS NOT NULL AND NOT f.own_format AND f.purpose_ok IS NOT NULL
                       AND length(f.purpose_long) > 420 THEN 'Назначение в короткой форме (дата один раз)' END,
             CASE WHEN f.has_opening THEN 'Есть начальный долг: назначение «погашення заборгованості» показать заказчику' END,
             CASE WHEN f.amount < f.invoices_sum THEN
               'Платёжка меньше накладных на ' || (f.invoices_sum - f.amount)
               || ': долг поставщика меньше (см. explanation fn_payment_audit)' END
           ) AS note
      FROM fin f
  ), au AS (
    SELECT a.to_pay_new FROM fn_payment_audit(p_date) a WHERE a.row_type = 'ИТОГО'
  ), cov AS (
    SELECT count(*) AS n, coalesce(sum(ln.balance), 0) AS s FROM ln WHERE ln.pay_no IS NULL
  )
  SELECT r.row_type, r.pay_no, r.supplier_id, r.supplier, r.delivery_date, r.invoices, r.numbers,
         r.invoices_sum, r.amount, r.vat, r.overdue, r.check_status, r.purpose, r.purpose_len, r.note
    FROM (
      SELECT 'ИТОГО'::text AS row_type,
             count(*)::int AS pay_no,
             NULL::int AS supplier_id,
             'на ' || to_char(p_date, 'DD.MM.YYYY') || ': поставщиков ' || count(DISTINCT x.supplier_id) AS supplier,
             NULL::date AS delivery_date,
             coalesce(sum(x.invoices), 0)::int AS invoices,
             NULL::text AS numbers,
             coalesce(sum(x.invoices_sum), 0) AS invoices_sum,
             coalesce(sum(x.amount), 0) AS amount,
             sum(x.vat) AS vat,
             bool_or(x.overdue) AS overdue,
             CASE WHEN coalesce(sum(x.amount), 0) <> coalesce((SELECT au.to_pay_new FROM au), 0)
                    OR count(*) FILTER (WHERE x.check_status = 'ПРОВЕРИТЬ') > 0
                  THEN 'ПРОВЕРИТЬ' ELSE 'OK' END AS check_status,
             NULL::text AS purpose, NULL::int AS purpose_len,
             concat_ws('. ',
               'Платёжек ' || count(*) || ' (поставщик + дата поставки), поставщиков ' || count(DISTINCT x.supplier_id)
                 || ', накладных ' || coalesce(sum(x.invoices), 0) || ', итог ' || coalesce(sum(x.amount), 0),
               CASE WHEN coalesce(sum(x.amount), 0) = coalesce((SELECT au.to_pay_new FROM au), 0)
                    THEN 'Итог совпадает с fn_payment_audit (to_pay_new)'
                    ELSE 'Итог НЕ совпадает с fn_payment_audit (to_pay_new ' || coalesce((SELECT au.to_pay_new FROM au), 0) || '): ошибка, сообщить' END,
               CASE WHEN (SELECT cov.n FROM cov) > 0 THEN
                 'Накладных без платежа (покрыты возвратами/платежами без номера): ' || (SELECT cov.n FROM cov)
                 || ' на ' || (SELECT cov.s FROM cov) END,
               CASE WHEN count(*) FILTER (WHERE x.check_status = 'ПРОВЕРИТЬ') > 0 THEN
                 'Платёжек «ПРОВЕРИТЬ»: ' || count(*) FILTER (WHERE x.check_status = 'ПРОВЕРИТЬ') END,
               CASE WHEN count(*) FILTER (WHERE x.purpose IS NULL) > 0 THEN
                 'Без готового назначения (см. note): ' || count(*) FILTER (WHERE x.purpose IS NULL) END
             ) AS note,
             0 AS sort_group
        FROM rows x
      UNION ALL
      SELECT x.row_type, x.pay_no, x.supplier_id, x.supplier, x.delivery_date, x.invoices, x.numbers,
             x.invoices_sum, x.amount, x.vat, x.overdue, x.check_status, x.purpose, x.purpose_len, x.note,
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
BEGIN
  IF NOT has_function_privilege('claude_rw', 'fn_payment_split(date)', 'EXECUTE')
     OR NOT has_function_privilege('viewer_ro', 'fn_payment_split(date)', 'EXECUTE')
     OR NOT has_function_privilege('claude_rw', 'fn_payment_split_lines(date)', 'EXECUTE')
     OR NOT has_function_privilege('viewer_ro', 'fn_payment_split_lines(date)', 'EXECUTE') THEN
    RAISE EXCEPTION 'нет права EXECUTE на fn_payment_split / fn_payment_split_lines';
  END IF;
  -- итог разбивки = to_pay_new проверки
  SELECT * INTO t FROM fn_payment_split(current_date) WHERE row_type = 'ИТОГО';
  IF t.amount IS DISTINCT FROM (SELECT a.to_pay_new FROM fn_payment_audit(current_date) a WHERE a.row_type = 'ИТОГО') THEN
    RAISE EXCEPTION 'итог fn_payment_split (%) не совпадает с fn_payment_audit', t.amount;
  END IF;
END $$;

INSERT INTO schema_migrations (version) VALUES ('007_payment_split');

COMMIT;
