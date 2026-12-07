-- =====================================================================
-- 001_init.sql — начальная схема базы взаиморасчётов (ТЗ v1, разделы 3, 4, 6)
--
-- Запускать ОДИН раз, под ролью admin, в базе settlements:
--   psql -U admin -d settlements -f db/migrations/001_init.sql
-- Роли admin и claude_rw должны уже существовать (README, шаг 2).
-- Вся миграция выполняется в одной транзакции: при ошибке ничего не меняется.
-- =====================================================================

\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';   -- файл в UTF-8; консоль Windows по умолчанию в другой кодировке

BEGIN;

-- ---------------------------------------------------------------------
-- 0. Проверки перед запуском
-- ---------------------------------------------------------------------
DO $$
BEGIN
  IF current_user <> 'admin' THEN
    RAISE EXCEPTION 'Запускайте миграцию под ролью admin (сейчас: %)', current_user;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'claude_rw') THEN
    RAISE EXCEPTION 'Роль claude_rw не найдена: сначала создайте её (README, шаг 2)';
  END IF;
END $$;

-- Учёт применённых миграций
CREATE TABLE schema_migrations (
  version    text PRIMARY KEY,
  applied_at timestamptz NOT NULL DEFAULT now()
);

-- ---------------------------------------------------------------------
-- 1. Таблицы (ТЗ п. 3)
-- Деньги — numeric(12,2); номера накладных и ЕДРПОУ — text.
-- Ничего не удаляется физически: накладные аннулируются (voided_at).
-- ---------------------------------------------------------------------
CREATE TABLE suppliers (
  id            serial PRIMARY KEY,
  name          text NOT NULL UNIQUE,        -- как в накладной (юр. название)
  name_1c       text,                        -- как сейчас в 1С (для строки «еа кб …»)
  short_name    text,                        -- короткое имя для листов и комментария
  edrpou        text,                        -- ЕДРПОУ/ІПН
  iban          text,
  iban2         text,
  delay_days    int,                         -- NULL = срока оплаты нет
  pay_threshold numeric(12,2),               -- порог оплаты, если срока нет
  vat_payer     boolean NOT NULL DEFAULT true,
  goods_group   text,                        -- группа товара для назначения платежа
  note          text,
  active        boolean NOT NULL DEFAULT true
);

CREATE TABLE invoices (
  id           serial PRIMARY KEY,
  supplier_id  int NOT NULL REFERENCES suppliers,
  invoice_date date NOT NULL,                -- дата из шапки накладной
  number       text NOT NULL,                -- номер накладной; «Начальный долг» для сальдо
  shop         text NOT NULL CHECK (shop IN ('м1','м2')),
  total        numeric(12,2),                -- «Всього з ПДВ»; NULL = «нет суммы»
  vat          numeric(12,2),
  vat_calc     boolean NOT NULL DEFAULT false,   -- ПДВ посчитан (сумма×20/120)
  doc_type     text NOT NULL DEFAULT 'приход' CHECK (doc_type IN ('приход','возврат')),
  retail       numeric(12,2),                -- сумма по розничным ценам
  pay_type     text NOT NULL DEFAULT 'долг' CHECK (pay_type IN ('долг','опл')),
  paid_by      text,                         -- кто оплатил наличными (при «опл»)
  comment_1c   text,                         -- «<поставщик> м1|м2 долг» и т.п.
  is_opening   boolean NOT NULL DEFAULT false,
  voided_at    timestamptz,
  note         text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  -- номер уникален у поставщика среди НЕотменённых накладных (индекс invoices_number_active_uq ниже)
  UNIQUE (id, supplier_id),                  -- для проверки «платёж того же поставщика»
  -- ТЗ п. 4: суммы (в том числе у возврата) вводятся положительными
  CONSTRAINT invoices_amounts_not_negative
    CHECK (coalesce(total, 0) >= 0 AND coalesce(vat, 0) >= 0 AND coalesce(retail, 0) >= 0)
);

CREATE TABLE payments (
  id           serial PRIMARY KEY,
  payment_date date NOT NULL,
  supplier_id  int NOT NULL REFERENCES suppliers,
  invoice_id   int REFERENCES invoices,      -- NULL = платёж без номера (общий долг)
  amount       numeric(12,2) NOT NULL,
  method       text NOT NULL CHECK (method IN ('Приват24','наличные','другое')),
  for_date     date,                         -- дата оплачиваемой накладной («за дд.мм»)
  nd           text,                         -- N_D платёжки из нашего файла для Приват24
  bank_doc_no  text,                         -- номер платёжки в банке (из Приват24)
  bank_tx_id   text UNIQUE,                  -- идентификатор операции из выписки (защита от дублей)
  purpose      text,                         -- назначение платежа
  source       text NOT NULL DEFAULT 'вручную' CHECK (source IN ('Приват24','вручную')),
  status       text NOT NULL DEFAULT 'проведён'
    CHECK (status IN ('черновик','создан в Приват24','подписан','проведён','отклонён')),
  privat_ref   text,                         -- идентификатор в Приват24, ответ банка
  note         text,
  created_at   timestamptz NOT NULL DEFAULT now(),
  -- накладная, к которой привязан платёж, должна быть того же поставщика
  CONSTRAINT payments_invoice_same_supplier
    FOREIGN KEY (invoice_id, supplier_id) REFERENCES invoices (id, supplier_id)
);

CREATE TABLE settings (
  key   text PRIMARY KEY,                    -- payer_iban, privat_last_nd, …
  value text
);

CREATE TABLE change_log (
  id         bigserial PRIMARY KEY,
  changed_at timestamptz NOT NULL DEFAULT now(),
  table_name text,
  row_id     int,
  action     text,                           -- UPDATE / VOID / UNVOID / DELETE
  old_data   jsonb,
  new_data   jsonb,
  note       text,                           -- причина (SET LOCAL app.change_note = '…')
  changed_by text NOT NULL DEFAULT session_user
);

CREATE INDEX invoices_supplier_idx ON invoices (supplier_id);
CREATE INDEX invoices_date_idx     ON invoices (invoice_date);
-- дубль (поставщик + номер) блокируется; после отмены (voided_at) номер можно внести заново
CREATE UNIQUE INDEX invoices_number_active_uq ON invoices (supplier_id, number) WHERE voided_at IS NULL;
CREATE INDEX payments_supplier_idx ON payments (supplier_id);
CREATE INDEX payments_invoice_idx  ON payments (invoice_id);
CREATE INDEX payments_date_idx     ON payments (payment_date);
CREATE INDEX payments_nd_idx       ON payments (nd);
CREATE INDEX change_log_row_idx    ON change_log (table_name, row_id);

-- ---------------------------------------------------------------------
-- 2. Журнал изменений (ТЗ п. 3, 4, 6)
-- Пишет в change_log при UPDATE (аннулирование накладной = VOID) и при DELETE.
-- Причину правки можно передать так (в той же транзакции):
--   SET LOCAL app.change_note = 'исправлена сумма по слову заказчика';
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_change_log() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public, pg_temp AS $$
DECLARE
  v_action text;
  v_old    jsonb := CASE WHEN TG_OP IN ('UPDATE','DELETE') THEN to_jsonb(OLD) END;
  v_new    jsonb := CASE WHEN TG_OP = 'UPDATE' THEN to_jsonb(NEW) END;
  v_id     int;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    IF v_old = v_new THEN
      RETURN NEW;                            -- ничего не изменилось
    END IF;
    v_action := CASE
      WHEN v_old ? 'voided_at' AND v_old->>'voided_at' IS NULL AND v_new->>'voided_at' IS NOT NULL THEN 'VOID'
      WHEN v_old ? 'voided_at' AND v_old->>'voided_at' IS NOT NULL AND v_new->>'voided_at' IS NULL THEN 'UNVOID'
      ELSE 'UPDATE'
    END;
  ELSE
    v_action := TG_OP;
  END IF;

  IF coalesce(v_old, v_new) ? 'id' THEN
    v_id := (coalesce(v_old, v_new)->>'id')::int;
  END IF;

  INSERT INTO change_log (table_name, row_id, action, old_data, new_data, note)
  VALUES (TG_TABLE_NAME, v_id, v_action, v_old, v_new,
          nullif(current_setting('app.change_note', true), ''));

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END $$;

REVOKE ALL ON FUNCTION fn_change_log() FROM PUBLIC;

CREATE TRIGGER suppliers_change_log AFTER UPDATE OR DELETE ON suppliers
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();
CREATE TRIGGER invoices_change_log  AFTER UPDATE OR DELETE ON invoices
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();
CREATE TRIGGER payments_change_log  AFTER UPDATE OR DELETE ON payments
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();
CREATE TRIGGER settings_change_log  AFTER UPDATE OR DELETE ON settings
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();

-- Журнал нельзя править и удалять никому, кроме суперпользователя
CREATE FUNCTION fn_change_log_readonly() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION 'change_log: записи журнала не изменяются и не удаляются';
END $$;

CREATE TRIGGER change_log_readonly BEFORE UPDATE OR DELETE ON change_log
  FOR EACH ROW EXECUTE FUNCTION fn_change_log_readonly();

-- Удаление старых отменённых накладных (решение заказчика 19.11.2026).
-- Ничего не удаляется автоматически. Порядок раз в месяц:
--   1) Claude показывает список v_voided_old (отменены больше 30 дней назад);
--   2) заказчик подтверждает список;
--   3) делается копия базы (backup/backup.ps1);
--   4) под admin: SELECT fn_purge_voided(ARRAY[id, id, …]);
-- Удаляются только накладные из списка, которые отменены больше 30 дней назад
-- и к которым не привязан ни один платёж. Полная копия каждой удалённой строки
-- остаётся в change_log (action = 'DELETE'). claude_rw запускать функцию не может.
CREATE FUNCTION fn_purge_voided(p_ids int[]) RETURNS int
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
DECLARE
  n int;
BEGIN
  PERFORM set_config('app.change_note', 'удаление отменённой накладной по подтверждению заказчика', true);
  DELETE FROM invoices i
   WHERE i.id = ANY (p_ids)
     AND i.voided_at IS NOT NULL
     AND i.voided_at < now() - interval '30 days'
     AND NOT EXISTS (SELECT 1 FROM payments pm WHERE pm.invoice_id = i.id);
  GET DIAGNOSTICS n = ROW_COUNT;
  PERFORM set_config('app.change_note', '', true);
  RETURN n;
END $$;

REVOKE ALL ON FUNCTION fn_purge_voided(int[]) FROM PUBLIC;

-- ---------------------------------------------------------------------
-- 3. Представления (ТЗ п. 3 «Представления», п. 3.1)
-- ---------------------------------------------------------------------

-- Накладные с расчётом срока, оплаты, остатка, статуса и наценки.
-- Аннулированные (voided_at) сюда не попадают.
CREATE VIEW v_invoices AS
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
  i.created_at
FROM invoices i
JOIN suppliers s ON s.id = i.supplier_id
CROSS JOIN LATERAL (
  SELECT coalesce((SELECT sum(pm.amount) FROM payments pm
                    WHERE pm.invoice_id = i.id AND pm.status = 'проведён'), 0)
       + CASE WHEN i.pay_type = 'опл' THEN coalesce(i.total, 0) ELSE 0 END AS paid
) p
WHERE i.voided_at IS NULL;

-- Отменённые накладные старше 30 дней: кандидаты на удаление (список для заказчика).
-- has_payments = true — к накладной привязан платёж, такую не удалить.
CREATE VIEW v_voided_old AS
SELECT i.id, s.name AS supplier, i.invoice_date, i.number, i.shop, i.doc_type, i.total,
       i.voided_at, i.note,
       EXISTS (SELECT 1 FROM payments pm WHERE pm.invoice_id = i.id) AS has_payments
  FROM invoices i
  JOIN suppliers s ON s.id = i.supplier_id
 WHERE i.voided_at IS NOT NULL
   AND i.voided_at < now() - interval '30 days';

-- Долг по поставщикам + итоговая строка «ОБЩИЙ ДОЛГ».
--   закуплено  = приходы, возвраты = возвраты (положительным числом),
--   оплачено   = проведённые платежи (с номером и без) + накладные «опл»,
--   долг       = закуплено − возвраты − оплачено,
--   просрочено = остаток по просроченным накладным, но не больше долга
--                (платёж без номера уменьшает долг, но не конкретную накладную).
CREATE VIEW v_supplier_balance AS
WITH inv AS (
  SELECT supplier_id,
         sum(total) FILTER (WHERE doc_type = 'приход')                        AS purchased,
         sum(total) FILTER (WHERE doc_type = 'возврат')                       AS returned,
         sum(total_signed) FILTER (WHERE pay_type = 'опл')                    AS paid_cash,
         sum(balance) FILTER (WHERE status = 'ПРОСРОЧЕНА')                    AS overdue_raw,
         count(*) FILTER (WHERE status = 'нет суммы')                         AS no_sum_count
    FROM v_invoices
   GROUP BY supplier_id
), pay AS (
  SELECT supplier_id, sum(amount) AS paid
    FROM payments
   WHERE status = 'проведён'
   GROUP BY supplier_id
), per_supplier AS (
  SELECT s.id                                                    AS supplier_id,
         s.name                                                  AS supplier,
         s.short_name,
         s.delay_days,
         s.pay_threshold,
         coalesce(inv.purchased, 0)                              AS purchased,
         coalesce(inv.returned, 0)                               AS returned,
         coalesce(pay.paid, 0) + coalesce(inv.paid_cash, 0)      AS paid,
         coalesce(inv.purchased, 0) - coalesce(inv.returned, 0)
           - coalesce(pay.paid, 0) - coalesce(inv.paid_cash, 0)  AS debt,
         coalesce(inv.overdue_raw, 0)                            AS overdue_raw,
         coalesce(inv.no_sum_count, 0)                           AS no_sum_count
    FROM suppliers s
    LEFT JOIN inv ON inv.supplier_id = s.id
    LEFT JOIN pay ON pay.supplier_id = s.id
)
SELECT supplier_id, supplier, short_name, delay_days, pay_threshold,
       purchased, returned, paid, debt,
       least(overdue_raw, greatest(debt, 0)) AS overdue,
       no_sum_count,
       CASE WHEN delay_days IS NULL AND pay_threshold IS NOT NULL AND debt >= pay_threshold
            THEN 'ПЛАТИТЬ' END               AS pay_flag,
       0 AS sort_order
  FROM per_supplier
UNION ALL
SELECT NULL, 'ОБЩИЙ ДОЛГ', NULL, NULL, NULL,
       sum(purchased), sum(returned), sum(paid), sum(debt),
       sum(least(overdue_raw, greatest(debt, 0))),
       sum(no_sum_count), NULL,
       1
  FROM per_supplier;

-- Следующий день проплат строго после даты (дни проплат: вторник и пятница).
-- Вт → Пт, Пт → Вт, Ср/Чт → Пт, Сб/Вс/Пн → Вт.
CREATE FUNCTION fn_next_pay_day(p_date date) RETURNS date
LANGUAGE sql IMMUTABLE AS $$
  SELECT min(d)::date
    FROM generate_series(p_date + 1, p_date + 7, interval '1 day') AS g(d)
   WHERE extract(isodow FROM d) IN (2, 5);   -- 2 = вторник, 5 = пятница
$$;

-- «Что оплатить» на день проплат p_date (по умолчанию сегодня).
-- Попадают неоплаченные приходные накладные:
--   reason = 'срок'       — due_date ≤ следующего дня проплат,
--   reason = 'ПРОСРОЧЕНА' — срок уже прошёл,
--   reason = 'порог'      — поставщик без срока, долг ≥ порога (все его открытые накладные).
-- to_pay_supplier — итог к оплате по поставщику: сумма остатков, но не больше
-- его общего долга (учитывает возвраты и платежи без номера).
-- grand_total — общий итог по списку. no_iban = true — нет IBAN, выделить.
CREATE FUNCTION v_to_pay(p_date date DEFAULT current_date)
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
           least(sum(l.balance) OVER (PARTITION BY l.supplier_id), l.supplier_debt) AS to_pay_supplier
      FROM lines l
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

-- Карточка поставщика (отчёт 2): реквизиты, накладные, платежи, итог.
-- section: 'реквизиты' | 'накладная' | 'платёж' | 'итого'.
CREATE FUNCTION v_supplier_card(p_supplier_id int)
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

-- Данные для учётного листа за день (отчёт 3).
-- section 'накладная' — накладные с датой invoice_date = p_date;
-- section 'оплата'    — проведённые платежи с payment_date = p_date.
CREATE FUNCTION v_day_data(p_date date DEFAULT current_date)
RETURNS TABLE (
  section    text,
  dt         date,
  supplier   text,
  short_name text,
  doc_type   text,
  pay_type   text,
  paid_by    text,
  shop       text,
  number     text,
  total      numeric,
  vat        numeric,
  retail     numeric,
  markup_k   numeric,
  markup_pct numeric,
  comment_1c text,
  amount     numeric,
  method     text,
  bank_doc_no text,
  invoice_no text
)
LANGUAGE sql STABLE AS $$
  SELECT x.section, x.dt, x.supplier, x.short_name, x.doc_type, x.pay_type, x.paid_by,
         x.shop, x.number, x.total, x.vat, x.retail, x.markup_k, x.markup_pct, x.comment_1c,
         x.amount, x.method, x.bank_doc_no, x.invoice_no
  FROM (
    SELECT 1 AS sort_section, 'накладная'::text AS section, vi.invoice_date AS dt, vi.supplier, vi.short_name, vi.doc_type,
           vi.pay_type, vi.paid_by, vi.shop, vi.number, vi.total, vi.vat, vi.retail,
           vi.markup_k, vi.markup_pct, vi.comment_1c,
           NULL::numeric, NULL::text, NULL::text, NULL::text
      FROM v_invoices vi
     WHERE vi.invoice_date = p_date
    UNION ALL
    SELECT 2, 'оплата', pm.payment_date, s.name, s.short_name, NULL, NULL, NULL, NULL, NULL,
           NULL, NULL, NULL, NULL, NULL, NULL,
           pm.amount, pm.method, pm.bank_doc_no, i.number
      FROM payments pm
      JOIN suppliers s ON s.id = pm.supplier_id
      LEFT JOIN invoices i ON i.id = pm.invoice_id
     WHERE pm.payment_date = p_date
       AND pm.status = 'проведён'
  ) x (sort_section, section, dt, supplier, short_name, doc_type, pay_type, paid_by, shop,
         number, total, vat, retail, markup_k, markup_pct, comment_1c, amount, method,
         bank_doc_no, invoice_no)
  ORDER BY x.sort_section, x.supplier, x.number;   -- сначала накладные, потом оплаты
$$;

-- Сверка с поставщиком за период (отчёт 4).
-- Строки по порядку: 'сальдо на начало'; накладные и платежи периода по дате;
-- 'обороты: закуплено' / 'обороты: возвраты' / 'обороты: оплачено'; 'сальдо на конец'.
-- debit  — увеличивает наш долг (приход), credit — уменьшает (возврат, платёж).
-- Накладная «опл» показывается накладной и сразу оплатой наличными той же датой.
-- Учитываются только проведённые платежи и неаннулированные накладные.
CREATE FUNCTION fn_reconciliation(p_supplier_id int, p_from date, p_to date)
RETURNS TABLE (
  line_no     int,
  section     text,
  dt          date,
  doc_no      text,
  kind        text,
  debit       numeric,
  credit      numeric,
  bank_doc_no text,
  invoice_no  text,
  saldo       numeric
)
LANGUAGE sql STABLE AS $$
  WITH moves AS (
    -- накладные (приход — дебет, возврат — кредит)
    SELECT vi.invoice_date AS dt, 1 AS ord, vi.id AS src_id,
           vi.number AS doc_no, vi.doc_type AS kind,
           CASE WHEN vi.doc_type = 'приход'  THEN coalesce(vi.total, 0) ELSE 0 END AS debit,
           CASE WHEN vi.doc_type = 'возврат' THEN coalesce(vi.total, 0) ELSE 0 END AS credit,
           NULL::text AS bank_doc_no, NULL::text AS invoice_no
      FROM v_invoices vi
     WHERE vi.supplier_id = p_supplier_id
    UNION ALL
    -- оплата сразу наличными (накладные «опл»)
    SELECT vi.invoice_date, 2, vi.id, NULL, 'оплата наличными' || coalesce(' (' || vi.paid_by || ')', ''),
           CASE WHEN vi.doc_type = 'возврат' THEN coalesce(vi.total, 0) ELSE 0 END,
           CASE WHEN vi.doc_type = 'приход'  THEN coalesce(vi.total, 0) ELSE 0 END,
           NULL, vi.number
      FROM v_invoices vi
     WHERE vi.supplier_id = p_supplier_id AND vi.pay_type = 'опл'
    UNION ALL
    -- платежи
    SELECT pm.payment_date, 3, pm.id, pm.nd, 'платёж (' || pm.method || ')',
           0, pm.amount, pm.bank_doc_no, i.number
      FROM payments pm
      LEFT JOIN invoices i ON i.id = pm.invoice_id
     WHERE pm.supplier_id = p_supplier_id AND pm.status = 'проведён'
  ), opening AS (
    SELECT coalesce(sum(debit - credit), 0) AS saldo FROM moves WHERE dt < p_from
  ), period AS (
    SELECT * FROM moves WHERE dt BETWEEN p_from AND p_to
  ), totals AS (
    SELECT coalesce(sum(debit) FILTER (WHERE ord = 1), 0)  AS purchased,
           coalesce(sum(credit) FILTER (WHERE ord = 1), 0) AS returned,
           coalesce(sum(credit) FILTER (WHERE ord > 1), 0)
             - coalesce(sum(debit) FILTER (WHERE ord > 1), 0) AS paid
      FROM period
  ), lines AS (
    SELECT 0 AS grp, NULL::date AS dt, 0 AS ord, 0 AS src_id,
           'сальдо на начало'::text AS section, NULL::text AS doc_no,
           to_char(p_from, 'DD.MM.YYYY') AS kind,
           NULL::numeric AS debit, NULL::numeric AS credit,
           NULL::text AS bank_doc_no, NULL::text AS invoice_no,
           o.saldo
      FROM opening o
    UNION ALL
    SELECT 1, p.dt, p.ord, p.src_id,
           CASE WHEN p.ord = 1 THEN 'накладная' ELSE 'платёж' END,
           p.doc_no, p.kind, p.debit, p.credit, p.bank_doc_no, p.invoice_no,
           o.saldo + sum(p.debit - p.credit) OVER (ORDER BY p.dt, p.ord, p.src_id)
      FROM period p CROSS JOIN opening o
    UNION ALL
    SELECT 2, NULL, 1, 0, 'обороты: закуплено', NULL, NULL, t.purchased, NULL, NULL, NULL, NULL FROM totals t
    UNION ALL
    SELECT 2, NULL, 2, 0, 'обороты: возвраты',  NULL, NULL, NULL, t.returned, NULL, NULL, NULL FROM totals t
    UNION ALL
    SELECT 2, NULL, 3, 0, 'обороты: оплачено',  NULL, NULL, NULL, t.paid, NULL, NULL, NULL FROM totals t
    UNION ALL
    SELECT 3, NULL, 0, 0, 'сальдо на конец', NULL, to_char(p_to, 'DD.MM.YYYY'), NULL, NULL, NULL, NULL,
           o.saldo + t.purchased - t.returned - t.paid
      FROM opening o CROSS JOIN totals t
  )
  SELECT (row_number() OVER (ORDER BY grp, dt, ord, src_id))::int,
         section, dt, doc_no, kind, debit, credit, bank_doc_no, invoice_no, saldo
    FROM lines
   ORDER BY grp, dt, ord, src_id;
$$;

-- ---------------------------------------------------------------------
-- 4. Права (ТЗ п. 6)
-- claude_rw: SELECT/INSERT/UPDATE на рабочие таблицы, без DELETE/TRUNCATE.
-- change_log и schema_migrations — только чтение (журнал пишет триггер).
-- DROP и прочий DDL claude_rw недоступны: объекты принадлежат admin.
-- ---------------------------------------------------------------------
DO $$
BEGIN
  EXECUTE format('REVOKE ALL ON DATABASE %I FROM PUBLIC', current_database());
  EXECUTE format('GRANT CONNECT, TEMPORARY ON DATABASE %I TO claude_rw', current_database());
END $$;

REVOKE CREATE ON SCHEMA public FROM PUBLIC;
GRANT USAGE ON SCHEMA public TO claude_rw;

REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC;
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM claude_rw;
GRANT SELECT, INSERT, UPDATE ON suppliers, invoices, payments, settings TO claude_rw;
GRANT SELECT ON change_log, schema_migrations TO claude_rw;
GRANT SELECT ON v_invoices, v_supplier_balance, v_voided_old TO claude_rw;

GRANT USAGE, SELECT ON SEQUENCE suppliers_id_seq, invoices_id_seq, payments_id_seq TO claude_rw;

GRANT EXECUTE ON FUNCTION fn_next_pay_day(date), v_to_pay(date), v_supplier_card(int),
                          v_day_data(date), fn_reconciliation(int, date, date) TO claude_rw;

INSERT INTO schema_migrations (version) VALUES ('001_init');

COMMIT;
