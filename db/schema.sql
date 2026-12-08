-- =====================================================================
-- schema.sql — АКТУАЛЬНАЯ схема базы (сумма всех миграций, сейчас: 001_init, 002_rules, 003_viewer, 004_taxes, 005_received_date, 006_payment_audit, 007_payment_split, 008_split_returns, 009_counterparties_1c, 010_due_from_received, 011_pay_fixed, 012_to_pay_fifo, 013_returns_same_day).
-- Справочный файл: чтобы понять структуру, читать его.
-- Менять базу только миграциями db/migrations/NNN_*.sql; после каждой миграции
-- этот файл обновляется, чтобы совпадать со схемой после всех миграций.
-- Можно развернуть пустую базу сразу из него (под admin):
--   psql -U admin -d settlements -f db/schema.sql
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
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'viewer_ro') THEN
    RAISE EXCEPTION 'Роль viewer_ro не найдена: сначала под postgres выполните db/roles/viewer_ro.sql';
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
  active        boolean NOT NULL DEFAULT true,
  -- фиксированная сумма одной платёжки (миграция 011_pay_fixed): только без
  -- срока; при долге ≥ pay_threshold платить её, не больше долга
  pay_fixed_amount numeric(12,2) CHECK (pay_fixed_amount IS NULL OR pay_fixed_amount > 0)
);

CREATE TABLE invoices (
  id           serial PRIMARY KEY,
  supplier_id  int NOT NULL REFERENCES suppliers,
  invoice_date date NOT NULL,                -- дата из шапки накладной (от неё срок оплаты)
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
  received_date date,                        -- дата фактического прихода товара (005; называет заказчик)
  applied_to_invoice_id int,                 -- только у возврата: из какой накладной вычтен (006)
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
  (coalesce(i.received_date, i.invoice_date) + s.delay_days)            AS due_date,    -- от даты прихода (010)
  p.paid,
  i.total - p.paid                                                       AS balance,
  CASE
    WHEN i.total IS NULL                                   THEN 'нет суммы'
    WHEN i.doc_type = 'возврат' AND i.applied_to_invoice_id IS NOT NULL THEN 'возврат вычтен'
    WHEN i.doc_type = 'возврат'                            THEN 'возврат'
    WHEN i.total - p.paid <= 0.005                         THEN 'оплачена'
    WHEN (coalesce(i.received_date, i.invoice_date) + s.delay_days) < current_date THEN 'ПРОСРОЧЕНА'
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
-- его общего долга и не больше «долг − накладные с более поздним сроком +
-- незачтённые возвраты»: платежи без накладной покрывают самые старые накладные
-- (012_to_pay_fifo). Поставщик, у которого всё покрыто, в список не попадает.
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

-- ---------------------------------------------------------------------
-- 5. Правила работы Claude (миграция 002_rules)
-- Правило не удаляется: ненужное выключается (active = false), старый текст
-- остаётся в change_log. locked = true — правило безопасности: его меняет
-- только admin (владелец), claude_rw может лишь читать.
-- ---------------------------------------------------------------------
CREATE TABLE rules (
  id          serial PRIMARY KEY,
  scope       text NOT NULL CHECK (scope IN ('общее','поставщик','магазин')),
  supplier_id int REFERENCES suppliers,      -- только для scope = 'поставщик'
  shop        text CHECK (shop IN ('м1','м2')),  -- только для scope = 'магазин'
  category    text NOT NULL,                 -- накладные, платежи, оплата, Приват24, безопасность, … (список в INSTRUCTION.md)
  title       text NOT NULL,                 -- коротко, о чём правило
  body        text NOT NULL,                 -- текст правила
  source      text,                          -- откуда: «ТЗ п. 4», «решение заказчика 19.11.2026», …
  author      text,                          -- кто установил: Owner, Dev, ТЗ
  active      boolean NOT NULL DEFAULT true,
  locked      boolean NOT NULL DEFAULT false,
  created_at  timestamptz NOT NULL DEFAULT now(),
  updated_at  timestamptz NOT NULL DEFAULT now(),
  created_by  text NOT NULL DEFAULT session_user,
  CONSTRAINT rules_scope_target CHECK (
       (scope = 'общее'     AND supplier_id IS NULL     AND shop IS NULL)
    OR (scope = 'поставщик' AND supplier_id IS NOT NULL AND shop IS NULL)
    OR (scope = 'магазин'   AND supplier_id IS NULL     AND shop IS NOT NULL)),
  CONSTRAINT rules_text_not_empty CHECK (
    btrim(category) <> '' AND btrim(title) <> '' AND btrim(body) <> '')
);

-- Одно активное правило с таким заголовком на поставщика / магазин / общее
CREATE UNIQUE INDEX rules_active_title_uq
  ON rules (scope, coalesce(supplier_id, 0), coalesce(shop, ''), lower(btrim(title)))
  WHERE active;
CREATE INDEX rules_supplier_idx ON rules (supplier_id);

-- Дата изменения ставится сама; правила безопасности (locked) меняет только admin
CREATE FUNCTION fn_rules_guard() RETURNS trigger
LANGUAGE plpgsql SET search_path = public, pg_temp AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.created_at := now();
    NEW.updated_at := now();
    NEW.created_by := session_user;
    RETURN NEW;
  END IF;
  IF OLD.locked AND NOT pg_has_role(current_user, 'admin', 'MEMBER') THEN
    RAISE EXCEPTION 'Правило % защищено (правило безопасности): менять его может только владелец под admin', OLD.id;
  END IF;
  NEW.created_at := OLD.created_at;
  NEW.created_by := OLD.created_by;
  IF to_jsonb(NEW) - 'updated_at' IS DISTINCT FROM to_jsonb(OLD) - 'updated_at' THEN
    NEW.updated_at := now();
  ELSE
    NEW.updated_at := OLD.updated_at;
  END IF;
  RETURN NEW;
END $$;

REVOKE ALL ON FUNCTION fn_rules_guard() FROM PUBLIC;

CREATE TRIGGER rules_guard BEFORE INSERT OR UPDATE ON rules
  FOR EACH ROW EXECUTE FUNCTION fn_rules_guard();

-- Журнал: как у остальных таблиц (001_init, fn_change_log) — UPDATE и DELETE
CREATE TRIGGER rules_change_log AFTER UPDATE OR DELETE ON rules
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();

-- ---------------------------------------------------------------------
-- 6. Представление: активные правила, сначала общие, потом магазины,
-- потом поставщики. Claude читает его перед работой.
-- ---------------------------------------------------------------------
CREATE VIEW v_rules AS
SELECT r.id,
       r.scope,
       r.category,
       r.supplier_id,
       s.short_name AS supplier,
       r.shop,
       r.title,
       r.body,
       r.locked,
       r.source,
       r.author,
       r.updated_at
  FROM rules r
  LEFT JOIN suppliers s ON s.id = r.supplier_id
 WHERE r.active
 ORDER BY CASE r.scope WHEN 'общее' THEN 1 WHEN 'магазин' THEN 2 ELSE 3 END,
          s.short_name NULLS FIRST, r.shop NULLS FIRST, r.id;

-- ---------------------------------------------------------------------
-- 7. Права на правила (ТЗ п. 6)
-- claude_rw: читать всё; добавлять и менять правила только в рабочих
-- колонках. locked, даты и автора записи claude_rw не задаёт.
-- DELETE/TRUNCATE нет: ненужное правило выключается (active = false).
-- ---------------------------------------------------------------------
REVOKE ALL ON rules, v_rules FROM PUBLIC;
GRANT SELECT ON rules, v_rules TO claude_rw;
GRANT INSERT (scope, supplier_id, shop, category, title, body, source, author, active)
   ON rules TO claude_rw;
GRANT UPDATE (scope, supplier_id, shop, category, title, body, source, author, active)
   ON rules TO claude_rw;
GRANT USAGE, SELECT ON SEQUENCE rules_id_seq TO claude_rw;

INSERT INTO schema_migrations (version) VALUES ('002_rules');

-- ---------------------------------------------------------------------
-- 6. Просмотр людьми: viewer_ro, только чтение (миграция 003_viewer)
-- Роль создаёт postgres (db/roles/viewer_ro.sql): read-only транзакции,
-- без особых прав, до 10 подключений. Новые таблицы viewer_ro не видит,
-- пока миграция явно не выдаст SELECT.
-- ---------------------------------------------------------------------
DO $$
BEGIN
  EXECUTE format('GRANT CONNECT ON DATABASE %I TO viewer_ro', current_database());
END $$;
GRANT USAGE ON SCHEMA public TO viewer_ro;
GRANT SELECT ON suppliers, invoices, payments, settings, rules,
                change_log, schema_migrations TO viewer_ro;
GRANT SELECT ON v_invoices, v_supplier_balance, v_voided_old, v_rules TO viewer_ro;
GRANT EXECUTE ON FUNCTION fn_next_pay_day(date), v_to_pay(date), v_supplier_card(int),
                          v_day_data(date), fn_reconciliation(int, date, date) TO viewer_ro;

INSERT INTO schema_migrations (version) VALUES ('003_viewer');

-- ---------------------------------------------------------------------
-- 7. Оплаты налогов (миграция 004_taxes): таблица
-- Суммы положительные. Ошибочную строку не удалять: status = 'отклонён'
-- и причина в note. Статусы — как у payments.
-- ---------------------------------------------------------------------
CREATE TABLE tax_payments (
  id               serial PRIMARY KEY,
  payment_date     date NOT NULL,              -- дата оплаты (дата платёжки)
  tax_kind         text NOT NULL,              -- ПДВ, ЄП, ЄСВ, ПДФО, військовий збір, акциз, ліцензія, …
  period           text,                       -- за какой период, как в назначении: «жовтень 2026», «III квартал 2026»
  amount           numeric(12,2) NOT NULL,
  nd               text,                       -- номер платёжки из общего счётчика settings.privat_last_nd
  purpose          text,                       -- назначение платежа
  recipient        text,                       -- получатель (ГУ ДПС, казначейство …)
  recipient_edrpou text,                       -- код получателя
  recipient_iban   text,                       -- счёт получателя
  method           text NOT NULL DEFAULT 'Приват24' CHECK (method IN ('Приват24','наличные','другое')),
  status           text NOT NULL DEFAULT 'черновик'
    CHECK (status IN ('черновик','создан в Приват24','подписан','проведён','отклонён')),
  bank_doc_no      text,                       -- номер документа в банке (из выписки)
  bank_tx_id       text UNIQUE,                -- идентификатор операции из выписки (защита от дублей)
  note             text,
  created_at       timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT tax_payments_amount_positive CHECK (amount > 0),
  CONSTRAINT tax_payments_kind_not_blank CHECK (btrim(tax_kind) <> '')
);

-- Один номер платёжки — одна строка налога (отклонённые не считаются).
CREATE UNIQUE INDEX tax_payments_nd_uq ON tax_payments (nd) WHERE nd IS NOT NULL AND status <> 'отклонён';
CREATE INDEX tax_payments_date_idx ON tax_payments (payment_date);
CREATE INDEX tax_payments_kind_idx ON tax_payments (tax_kind);

CREATE TRIGGER tax_payments_change_log AFTER UPDATE OR DELETE ON tax_payments
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();

-- ---------------------------------------------------------------------
-- 7.1. Отчёты по налогам
-- v_tax_payments — все строки, новые сверху; counted = входит в «оплачено».
-- v_tax_summary  — итоги по месяцу оплаты и виду налога:
--   paid    — проведено банком,
--   pending — черновик / создан в Приват24 / подписан (ещё не прошло).
-- Отклонённые в итоги не входят.
-- ---------------------------------------------------------------------
CREATE VIEW v_tax_payments AS
SELECT t.id, t.payment_date, t.tax_kind, t.period, t.amount, t.nd, t.status,
       t.purpose, t.recipient, t.method, t.bank_doc_no, t.note,
       (t.status = 'проведён') AS counted
  FROM tax_payments t
 ORDER BY t.payment_date DESC, t.id DESC;

CREATE VIEW v_tax_summary AS
SELECT date_trunc('month', t.payment_date)::date AS month,
       t.tax_kind,
       sum(t.amount) FILTER (WHERE t.status = 'проведён')                                        AS paid,
       sum(t.amount) FILTER (WHERE t.status IN ('черновик','создан в Приват24','подписан'))       AS pending,
       count(*)                                                                                 AS payments
  FROM tax_payments t
 WHERE t.status <> 'отклонён'
 GROUP BY 1, 2
 ORDER BY 1 DESC, 2;

-- ---------------------------------------------------------------------
-- 7.2. Права на налоги
-- ---------------------------------------------------------------------
REVOKE ALL ON tax_payments, v_tax_payments, v_tax_summary FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON tax_payments TO claude_rw;
GRANT USAGE, SELECT ON SEQUENCE tax_payments_id_seq TO claude_rw;
GRANT SELECT ON v_tax_payments, v_tax_summary TO claude_rw;
GRANT SELECT ON tax_payments, v_tax_payments, v_tax_summary TO viewer_ro;

DO $$
BEGIN
  IF has_table_privilege('claude_rw', 'tax_payments', 'DELETE')
     OR has_table_privilege('claude_rw', 'tax_payments', 'TRUNCATE') THEN
    RAISE EXCEPTION 'claude_rw может удалять из tax_payments; так быть не должно';
  END IF;
  IF has_table_privilege('viewer_ro', 'tax_payments', 'INSERT')
     OR has_table_privilege('viewer_ro', 'tax_payments', 'UPDATE')
     OR has_table_privilege('viewer_ro', 'tax_payments', 'DELETE') THEN
    RAISE EXCEPTION 'viewer_ro может менять tax_payments; так быть не должно';
  END IF;
  IF NOT has_table_privilege('viewer_ro', 'v_tax_summary', 'SELECT') THEN
    RAISE EXCEPTION 'viewer_ro не может читать v_tax_summary';
  END IF;
END $$;

INSERT INTO schema_migrations (version) VALUES ('004_taxes');

-- ---------------------------------------------------------------------
-- 8. Дата прихода накладной (миграция 005_received_date)
-- Колонка invoices.received_date уже в CREATE TABLE выше, в v_invoices и
-- v_supplier_card; права входят в права на таблицу invoices.
-- ---------------------------------------------------------------------
COMMENT ON COLUMN invoices.received_date IS
  'Дата фактического прихода товара в магазин; invoice_date — дата с шапки накладной';
COMMENT ON COLUMN invoices.invoice_date IS
  'Дата с шапки накладной; от неё считается срок оплаты (due_date)';

INSERT INTO schema_migrations (version) VALUES ('005_received_date');

-- ---------------------------------------------------------------------
-- 9. Проверка подбора платежей и вычтенные возвраты (миграция 006_payment_audit)
-- Колонка invoices.applied_to_invoice_id — в CREATE TABLE выше, v_invoices и
-- v_supplier_card уже с ней.
-- ---------------------------------------------------------------------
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
                   || ' на ' || c.cut || ': платежи без накладной/возвраты покрывают самые старые накладные, платить '
                   || c.to_pay || CASE WHEN c.not_due > 0.005 THEN ' = долг − накладные с более поздним сроком ' || c.not_due
                                       ELSE ' = долг' END || ' (это НЕ ошибка базы)'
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

GRANT EXECUTE ON FUNCTION fn_payment_audit(date) TO claude_rw, viewer_ro;

INSERT INTO schema_migrations (version) VALUES ('006_payment_audit');

-- ---------------------------------------------------------------------
-- 10. Платёжки: поставщик + дата поставки (миграции 007_payment_split,
--     008_split_returns: вычет возвратов, назначение без дат)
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

GRANT EXECUTE ON FUNCTION fn_payment_split_lines(date), fn_payment_split(date) TO claude_rw, viewer_ro;

INSERT INTO schema_migrations (version) VALUES ('007_payment_split');
INSERT INTO schema_migrations (version) VALUES ('008_split_returns');

-- =====================================================================
-- 009_counterparties_1c — справочник контрагентов 1С (список заказчика 01.12.2026)
-- =====================================================================
-- ---------------------------------------------------------------------
-- 1. Таблица
-- ---------------------------------------------------------------------
CREATE TABLE counterparties_1c (
  id          serial PRIMARY KEY,
  name        text NOT NULL UNIQUE,            -- дословно как в справочнике контрагентов 1С
  supplier_id integer REFERENCES suppliers(id), -- поставщик базы (пусто — не привязан)
  note        text,                            -- пояснение (пометки в названии, служебные записи)
  active      boolean NOT NULL DEFAULT true,   -- есть в 1С сейчас; ненужное — false, не удалять
  created_at  timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT counterparties_1c_name_not_blank CHECK (btrim(name) <> '' AND name = btrim(name))
);
COMMENT ON TABLE counterparties_1c IS
  'Справочник контрагентов 1С (дословно). Название для файлов в 1С (РКО): по supplier_id; правило «Названия контрагентов 1С»';

-- У поставщика не больше одного действующего контрагента 1С.
CREATE UNIQUE INDEX counterparties_1c_supplier_uq ON counterparties_1c (supplier_id)
  WHERE supplier_id IS NOT NULL AND active;
CREATE INDEX counterparties_1c_lower_idx ON counterparties_1c (lower(name));

CREATE TRIGGER counterparties_1c_change_log AFTER UPDATE OR DELETE ON counterparties_1c
  FOR EACH ROW EXECUTE FUNCTION fn_change_log();

-- ---------------------------------------------------------------------
-- 2. Представление
-- ---------------------------------------------------------------------
CREATE VIEW v_counterparties_1c AS
SELECT c.id, c.name, c.active, c.note, c.supplier_id,
       s.name AS supplier_name, s.name_1c AS supplier_name_1c
  FROM counterparties_1c c
  LEFT JOIN suppliers s ON s.id = c.supplier_id
 ORDER BY lower(c.name);

-- ---------------------------------------------------------------------
-- 3. Demo list of 1C counterparties (the real list is not published)
-- ---------------------------------------------------------------------
INSERT INTO counterparties_1c (name, note) VALUES
  ('Demo Supplier A LLC', NULL),
  ('Demo Supplier B LLC', NULL),
  ('Demo Bakery C LLC', NULL),
  ('Demo Dairy D LLC', NULL),
  ('Demo Sole Trader E', NULL);

-- ---------------------------------------------------------------------
-- 4. Права
-- ---------------------------------------------------------------------
REVOKE ALL ON counterparties_1c, v_counterparties_1c FROM PUBLIC;
GRANT SELECT, INSERT, UPDATE ON counterparties_1c TO claude_rw;
GRANT USAGE, SELECT ON SEQUENCE counterparties_1c_id_seq TO claude_rw;
GRANT SELECT ON v_counterparties_1c TO claude_rw;
GRANT SELECT ON counterparties_1c, v_counterparties_1c TO viewer_ro;

INSERT INTO schema_migrations (version) VALUES ('009_counterparties_1c');
INSERT INTO schema_migrations (version) VALUES ('010_due_from_received');  -- v_invoices уже со сроком от даты прихода
COMMENT ON COLUMN suppliers.pay_fixed_amount IS
  'Фиксированная сумма одной платёжки (только без отсрочки): при долге ≥ pay_threshold платить её, не больше долга (011)';
INSERT INTO schema_migrations (version) VALUES ('011_pay_fixed');          -- функции выше уже с фиксированной суммой
INSERT INTO schema_migrations (version) VALUES ('012_to_pay_fifo');        -- v_to_pay выше уже с покрытием самых старых накладных
INSERT INTO schema_migrations (version) VALUES ('013_returns_same_day');   -- возвраты: к накладной своего дня прихода, в назначении «за вирахуванням»

COMMIT;
