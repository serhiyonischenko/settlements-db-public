-- =====================================================================
-- smoke_test.sql — автоматическая проверка схемы (ТЗ раздел 10, критерии приёмки).
--
-- Запускать под ролью claude_rw на ТЕСТОВОЙ базе (или на рабочей до боевого запуска):
--   psql -U claude_rw -d settlements -f tests/smoke_test.sql
-- Всё выполняется в одной транзакции и в конце откатывается (ROLLBACK):
-- данные в базе не остаются (только счётчики id сдвигаются вперёд).
-- Успех: в конце строка «ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ». Ошибка: ERROR с описанием.
-- Нужны правила (миграция 002 + db/seed/002_rules_seed.sql).
-- Тест создаёт своих поставщиков «T-…» и проверяет только их, поэтому
-- настоящие накладные и платежи в базе на результат не влияют.
-- =====================================================================
\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';

BEGIN;

CREATE TEMP TABLE t_ids (k text PRIMARY KEY, id int);

-- ---------- тестовые данные (даты относительно сегодня) ----------
DO $$
DECLARE
  s_pal int;
  s_un  int;
  s_nal int;
  v int;
BEGIN
  -- Свои тестовые поставщики (условия как у Supplier A, Supplier U и Supplier N)
  INSERT INTO suppliers (name, short_name, delay_days, pay_threshold, vat_payer)
  VALUES ('T-ТЕСТ Supplier A', 'T-Supplier A', NULL, 5000, true) RETURNING id INTO s_pal;
  INSERT INTO suppliers (name, short_name, delay_days, pay_threshold, vat_payer)
  VALUES ('T-ТЕСТ Supplier U', 'T-Supplier U', 6, NULL, true) RETURNING id INTO s_un;
  INSERT INTO suppliers (name, short_name, delay_days, pay_threshold, vat_payer)
  VALUES ('T-ТЕСТ Supplier N', 'T-Supplier N', 6, NULL, false) RETURNING id INTO s_nal;
  INSERT INTO t_ids VALUES ('pal', s_pal), ('un', s_un), ('nal', s_nal);

  -- Supplier A (без срока, порог 5000): 3000 + 2500 = 5500 ≥ 5000 → ПЛАТИТЬ
  INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, vat)
  VALUES (s_pal, current_date - 5, 'T-P1', 'м1', 3000, 500),
         (s_pal, current_date - 2, 'T-P2', 'м2', 2500, 416.67);

  -- Supplier U (6 дн.)
  INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, vat, retail)
  VALUES (s_un, current_date - 10, 'T-U1', 'м1', 1000, 166.67, 1250) RETURNING id INTO v;
  INSERT INTO t_ids VALUES ('u1', v);                    -- просрочена
  INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, vat)
  VALUES (s_un, current_date - 1, 'T-U2', 'м2', 2000, 333.33) RETURNING id INTO v;
  INSERT INTO t_ids VALUES ('u2', v);                    -- частично
  INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, vat, pay_type, paid_by)
  VALUES (s_un, current_date, 'T-U3', 'м1', 700, 116.67, 'опл', 'Dev') RETURNING id INTO v;
  INSERT INTO t_ids VALUES ('u3', v);                    -- оплачена сразу
  INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, vat, doc_type, retail)
  VALUES (s_un, current_date, 'T-U4', 'м1', 300, 50, 'возврат', 390) RETURNING id INTO v;
  INSERT INTO t_ids VALUES ('u4', v);                    -- возврат
  INSERT INTO invoices (supplier_id, invoice_date, number, shop, total)
  VALUES (s_un, current_date, 'T-U5', 'м2', NULL) RETURNING id INTO v;
  INSERT INTO t_ids VALUES ('u5', v);                    -- нет суммы

  -- Платежи Supplier U: 500 по T-U2, 100 без номера, черновик 1000 по T-U1 (не считается)
  INSERT INTO payments (payment_date, supplier_id, invoice_id, amount, method, bank_tx_id, bank_doc_no, source)
  VALUES (current_date, s_un, (SELECT id FROM t_ids WHERE k = 'u2'), 500, 'Приват24', 'TX-1', '777', 'Приват24');
  INSERT INTO payments (payment_date, supplier_id, amount, method)
  VALUES (current_date, s_un, 100, 'наличные');
  INSERT INTO payments (payment_date, supplier_id, invoice_id, amount, method, status, nd)
  VALUES (current_date, s_un, (SELECT id FROM t_ids WHERE k = 'u1'), 1000, 'Приват24', 'черновик', '9531');

  -- Supplier N (без ПДВ): одна накладная, будет аннулирована
  INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, vat)
  VALUES (s_nal, current_date, 'T-N1', 'м1', 400, 0) RETURNING id INTO v;
  INSERT INTO t_ids VALUES ('n1', v);
END $$;

-- ---------- проверки ----------
DO $$
DECLARE
  s_un  int := (SELECT id FROM t_ids WHERE k = 'un');
  s_pal int := (SELECT id FROM t_ids WHERE k = 'pal');
  s_nal int := (SELECT id FROM t_ids WHERE k = 'nal');
  r record;
  n int;
  ok boolean;
BEGIN
  -- 1. Дубль (поставщик + номер) блокируется
  BEGIN
    INSERT INTO invoices (supplier_id, invoice_date, number, shop, total)
    VALUES (s_un, current_date, 'T-U1', 'м1', 1);
    RAISE EXCEPTION 'FAIL: дубль накладной не заблокирован';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;

  -- 2. Статусы накладных
  SELECT string_agg(number || '=' || status, ',' ORDER BY number) INTO r
    FROM v_invoices WHERE supplier_id = s_un;
  IF r.string_agg <> 'T-U1=ПРОСРОЧЕНА,T-U2=частично,T-U3=оплачена,T-U4=возврат,T-U5=нет суммы' THEN
    RAISE EXCEPTION 'FAIL: статусы %', r.string_agg;
  END IF;

  -- 3. Наценка по накладной
  SELECT markup_k, markup_pct INTO r FROM v_invoices WHERE number = 'T-U1';
  IF r.markup_k <> 1.25 OR r.markup_pct <> 25 THEN
    RAISE EXCEPTION 'FAIL: наценка % / %', r.markup_k, r.markup_pct;
  END IF;

  -- 4. Долг: 1000 + 2000 + 700 − 300(возврат) − 700(опл) − 500 − 100 = 2100; черновик не считается
  SELECT * INTO r FROM v_supplier_balance WHERE supplier_id = s_un;
  IF r.debt <> 2100 OR r.purchased <> 3700 OR r.returned <> 300 OR r.paid <> 1300
     OR r.overdue <> 1000 OR r.no_sum_count <> 1 THEN
    RAISE EXCEPTION 'FAIL: баланс Supplier U %', row_to_json(r);
  END IF;
  SELECT * INTO r FROM v_supplier_balance WHERE supplier_id = s_pal;
  IF r.debt <> 5500 OR r.pay_flag IS DISTINCT FROM 'ПЛАТИТЬ' THEN
    RAISE EXCEPTION 'FAIL: баланс Supplier A %', row_to_json(r);
  END IF;
  SELECT debt INTO r FROM v_supplier_balance WHERE supplier IS NOT DISTINCT FROM 'ОБЩИЙ ДОЛГ' AND supplier_id IS NULL;
  IF r.debt <> (SELECT sum(debt) FROM v_supplier_balance WHERE supplier_id IS NOT NULL) THEN
    RAISE EXCEPTION 'FAIL: итоговая строка';
  END IF;

  -- 5. Повторная выписка (тот же bank_tx_id) не создаёт дубль
  BEGIN
    INSERT INTO payments (payment_date, supplier_id, amount, method, bank_tx_id, source)
    VALUES (current_date, s_un, 500, 'Приват24', 'TX-1', 'Приват24');
    RAISE EXCEPTION 'FAIL: дубль платежа по bank_tx_id';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;

  -- 6. Платёж нельзя привязать к накладной другого поставщика
  BEGIN
    INSERT INTO payments (payment_date, supplier_id, invoice_id, amount, method)
    VALUES (current_date, s_pal, (SELECT id FROM t_ids WHERE k = 'u1'), 1, 'наличные');
    RAISE EXCEPTION 'FAIL: платёж к чужой накладной';
  EXCEPTION WHEN foreign_key_violation THEN NULL;
  END;

  -- 7. Отрицательная сумма накладной не принимается
  BEGIN
    INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, doc_type)
    VALUES (s_un, current_date, 'T-NEG', 'м1', -5, 'возврат');
    RAISE EXCEPTION 'FAIL: отрицательная сумма';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- 8. Дни проплат: вт → пт, пт → вт, ср → пт, сб → вт
  IF fn_next_pay_day('2026-11-17') <> '2026-11-20' OR fn_next_pay_day('2026-11-20') <> '2026-11-24'
     OR fn_next_pay_day('2026-11-18') <> '2026-11-20' OR fn_next_pay_day('2026-11-21') <> '2026-11-24' THEN
    RAISE EXCEPTION 'FAIL: fn_next_pay_day';
  END IF;

  -- 9. «Что оплатить»: T-U1 (просрочена), T-U2 (срок через 5 дн. ≤ следующего дня проплат + до 7 дн.),
  --    Supplier A T-P1, T-P2 по порогу (Supplier N T-N1 тоже попадает, срок T+6). Итог Supplier U не больше долга (2100).
  SELECT string_agg(number || ':' || reason, ',' ORDER BY number) INTO r
    FROM v_to_pay(current_date + 6) WHERE supplier_id IN (s_pal, s_un);
  IF r.string_agg <> 'T-P1:порог,T-P2:порог,T-U1:ПРОСРОЧЕНА,T-U2:срок' THEN
    RAISE EXCEPTION 'FAIL: v_to_pay %', r.string_agg;
  END IF;
  SELECT DISTINCT to_pay_supplier INTO r FROM v_to_pay(current_date + 6) WHERE supplier_id = s_un;
  IF r.to_pay_supplier <> 2100 THEN
    RAISE EXCEPTION 'FAIL: к оплате Supplier U %', r.to_pay_supplier;
  END IF;
  -- итог по тестовым поставщикам: 5500 + 2100 + 400 (Supplier N T-N1)
  SELECT sum(t) INTO r FROM (SELECT DISTINCT supplier_id, to_pay_supplier AS t
                               FROM v_to_pay(current_date + 6)
                              WHERE supplier_id IN (s_pal, s_un, s_nal)) x;
  IF r.sum <> 8000 THEN
    RAISE EXCEPTION 'FAIL: итог v_to_pay по тестовым поставщикам %', r.sum;
  END IF;
  -- общий итог = сумма «к оплате» по всем поставщикам (с настоящими данными тоже)
  IF (SELECT count(DISTINCT grand_total) FROM v_to_pay(current_date + 6)) <> 1
     OR (SELECT DISTINCT grand_total FROM v_to_pay(current_date + 6))
        <> (SELECT sum(t) FROM (SELECT DISTINCT supplier_id, to_pay_supplier AS t
                                  FROM v_to_pay(current_date + 6)) y) THEN
    RAISE EXCEPTION 'FAIL: общий итог v_to_pay не равен сумме по поставщикам';
  END IF;

  -- 10. Сверка: сальдо на конец = текущий долг
  SELECT saldo INTO r FROM fn_reconciliation(s_un, current_date - 30, current_date)
   WHERE section = 'сальдо на конец';
  IF r.saldo <> 2100 THEN
    RAISE EXCEPTION 'FAIL: сверка сальдо %', r.saldo;
  END IF;
  -- сальдо на начало при периоде «вчера–сегодня» = накладные до вчера (1000)
  SELECT saldo INTO r FROM fn_reconciliation(s_un, current_date - 1, current_date)
   WHERE section = 'сальдо на начало';
  IF r.saldo <> 1000 THEN
    RAISE EXCEPTION 'FAIL: сверка сальдо на начало %', r.saldo;
  END IF;

  -- 11. Карточка поставщика и данные дня
  SELECT count(*) INTO n FROM v_supplier_card(s_un);
  IF n <> 1 + 5 + 3 + 1 THEN           -- реквизиты + 5 накладных + 3 платежа + итого
    RAISE EXCEPTION 'FAIL: карточка, строк %', n;
  END IF;
  SELECT count(*) INTO n FROM v_day_data(current_date) WHERE short_name LIKE 'T-%';
  IF n <> 4 + 2 THEN                   -- T-U3, T-U4, T-U5, T-N1 + 2 проведённых платежа
    RAISE EXCEPTION 'FAIL: v_day_data, строк %', n;
  END IF;

  -- 11a. Дата прихода (миграция 005): видна в v_invoices и в карточке
  IF EXISTS (SELECT 1 FROM information_schema.columns
              WHERE table_name = 'invoices' AND column_name = 'received_date') THEN
    UPDATE invoices SET received_date = invoice_date + 1 WHERE id = (SELECT id FROM t_ids WHERE k = 'n1');
    IF NOT EXISTS (SELECT 1 FROM v_invoices vi JOIN t_ids t ON t.k = 'n1' AND t.id = vi.id
                    WHERE vi.received_date = vi.invoice_date + 1) THEN
      RAISE EXCEPTION 'FAIL: received_date не видна в v_invoices';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM v_supplier_card((SELECT id FROM t_ids WHERE k = 'nal'))
                    WHERE section = 'накладная' AND info LIKE '%пришла %') THEN
      RAISE EXCEPTION 'FAIL: дата прихода не видна в карточке поставщика';
    END IF;
  END IF;

  -- 11b. «Надсмотрщик» (миграция 006): случай Supplier D 01.12 — возврат вычтен
  --      из накладной при оплате, но в базе ни к чему не привязан.
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '006_payment_audit') THEN
    DECLARE
      s_d int; d_ret int; d1 int; a record; t record;
    BEGIN
      INSERT INTO suppliers (name, short_name, delay_days, vat_payer, iban)
      VALUES ('T-ТЕСТ Supplier D', 'T-Supplier D', 7, true, 'UA000000000000000000000000000') RETURNING id INTO s_d;
      INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, doc_type)
      VALUES (s_d, current_date - 12, 'T-DR', 'м1', 349.26, 'возврат') RETURNING id INTO d_ret;
      INSERT INTO invoices (supplier_id, invoice_date, number, shop, total)
      VALUES (s_d, current_date - 11, 'T-D1', 'м2', 954.72) RETURNING id INTO d1;
      INSERT INTO invoices (supplier_id, invoice_date, number, shop, total)
      VALUES (s_d, current_date - 7, 'T-D2', 'м1', 3635.04),
             (s_d, current_date - 5, 'T-D3', 'м1', 1191.30);
      INSERT INTO payments (payment_date, supplier_id, invoice_id, amount, method, nd)
      VALUES (current_date - 4, s_d, d1, 605.46, 'Приват24', 'T-9805');   -- 954,72 − 349,26

      SELECT * INTO a FROM fn_payment_audit(current_date + 6) WHERE supplier_id = s_d;
      IF a.row_type <> 'к оплате' OR a.invoices <> 3 OR a.invoices_sum <> 5175.60
         OR a.supplier_debt <> 4826.34 OR a.to_pay <> 4826.34 OR a.cut <> 349.26
         OR a.open_returns <> 349.26 OR a.unexplained <> 0 OR a.check_status <> 'OK'
         OR a.explanation NOT LIKE '%похоже уже вычтен из накладной T-D1%' THEN
        RAISE EXCEPTION 'FAIL: fn_payment_audit, возврат не объяснён: %', row_to_json(a);
      END IF;

      -- привязали возврат к накладной: остаток T-D1 = 0, долг тот же
      UPDATE invoices SET applied_to_invoice_id = d1 WHERE id = d_ret;
      SELECT * INTO a FROM fn_payment_audit(current_date + 6) WHERE supplier_id = s_d;
      IF a.invoices <> 2 OR a.invoices_sum <> 4826.34 OR a.to_pay <> 4826.34 OR a.cut <> 0
         OR a.open_returns <> 0 OR a.unexplained <> 0 THEN
        RAISE EXCEPTION 'FAIL: fn_payment_audit после привязки возврата: %', row_to_json(a);
      END IF;
      IF (SELECT status FROM v_invoices WHERE id = d1) <> 'оплачена'
         OR (SELECT status FROM v_invoices WHERE id = d_ret) <> 'возврат вычтен'
         OR (SELECT debt FROM v_supplier_balance WHERE supplier_id = s_d) <> 4826.34 THEN
        RAISE EXCEPTION 'FAIL: привязка возврата меняет не то';
      END IF;
      -- вычесть возврат можно только из прихода
      BEGIN
        UPDATE invoices SET applied_to_invoice_id = d_ret WHERE id = d1;
        RAISE EXCEPTION 'FAIL: приход привязан как возврат';
      EXCEPTION WHEN check_violation THEN NULL;
      END;

      -- платёжка-черновик: «УЖЕ В ПЛАТЁЖКЕ», в новую — 0
      INSERT INTO payments (payment_date, supplier_id, invoice_id, amount, method, status, nd)
      SELECT current_date + 6, s_d, id, total, 'Приват24', 'черновик', 'T-9900'
        FROM invoices WHERE supplier_id = s_d AND number IN ('T-D2', 'T-D3');
      SELECT * INTO a FROM fn_payment_audit(current_date + 6) WHERE supplier_id = s_d;
      IF a.check_status <> 'УЖЕ В ПЛАТЁЖКЕ' OR a.in_payments <> 4826.34 OR a.to_pay_new <> 0
         OR a.in_payments_nd <> 'T-9900' THEN
        RAISE EXCEPTION 'FAIL: fn_payment_audit, черновик платёжки: %', row_to_json(a);
      END IF;

      -- ИТОГО = v_to_pay (число поставщиков, накладных, итог)
      SELECT * INTO t FROM fn_payment_audit(current_date + 6) WHERE row_type = 'ИТОГО';
      IF t.suppliers <> (SELECT count(DISTINCT supplier_id) FROM v_to_pay(current_date + 6))
         OR t.invoices <> (SELECT count(*) FROM v_to_pay(current_date + 6))
         OR t.to_pay <> coalesce((SELECT max(grand_total) FROM v_to_pay(current_date + 6)), 0) THEN
        RAISE EXCEPTION 'FAIL: ИТОГО fn_payment_audit не совпадает с v_to_pay: %', row_to_json(t);
      END IF;
      -- Supplier A (по порогу) и Supplier U в проверке объяснены
      IF EXISTS (SELECT 1 FROM fn_payment_audit(current_date + 6)
                  WHERE supplier_id IN (s_pal, s_un, s_nal) AND abs(unexplained) > 0.005) THEN
        RAISE EXCEPTION 'FAIL: fn_payment_audit, необъяснённая разница у тестовых поставщиков';
      END IF;
    END;
  END IF;

  -- 11c. Платёжка на поставщика за каждую дату поставки (миграция 007):
  --      Beer F приходил двумя днями по 2 накладные → 2 платёжки.
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '007_payment_split') THEN
    DECLARE
      s_f int; s_h int; h1 int; f_ret int; p record; t record; n int; a numeric;
    BEGIN
      INSERT INTO suppliers (name, short_name, delay_days, vat_payer, iban, goods_group)
      VALUES ('T-ТЕСТ BeerF', 'T-BeerF', 3, true, 'UA000000000000000000000000001', 'пиво') RETURNING id INTO s_f;
      INSERT INTO invoices (supplier_id, invoice_date, received_date, number, shop, total)
      VALUES (s_f, current_date - 6, NULL,             'T-F1', 'м1', 1000),
             (s_f, current_date - 6, current_date - 6, 'T-F2', 'м2', 200),
             (s_f, current_date - 5, current_date - 4, 'T-F3', 'м1', 300),   -- дата прихода решает
             (s_f, current_date - 4, NULL,             'T-F4', 'м2', 120);
      -- с миграции 008 возврат вычитается из ближайшей накладной (T-F4, та же дата);
      -- с 013 — из накладной того же дня прихода, в назначении «за вирахуванням повернення»
      IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '008_split_returns') THEN
        INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, doc_type)
        VALUES (s_f, current_date - 4, 'T-FR', 'м2', 20, 'возврат') RETURNING id INTO f_ret;
      END IF;
      SELECT count(*) INTO n FROM fn_payment_split(current_date + 6) WHERE supplier_id = s_f;
      IF n <> 2 THEN RAISE EXCEPTION 'FAIL: fn_payment_split, BeerF: платёжек % вместо 2', n; END IF;
      SELECT * INTO p FROM fn_payment_split(current_date + 6)
       WHERE supplier_id = s_f AND delivery_date = current_date - 6;
      IF p.invoices <> 2 OR p.amount <> 1200 OR p.vat <> 200 OR p.numbers <> 'T-F1, T-F2'
         OR p.purpose <> (CASE WHEN f_ret IS NULL
                              THEN 'Оплата за пиво згідно накладних №T-F1 від ' || to_char(current_date - 6, 'DD.MM.YYYY')
                                   || ', №T-F2 від ' || to_char(current_date - 6, 'DD.MM.YYYY') || ', у т.ч. ПДВ 20% 200,00 грн'
                              ELSE 'Оплата за пиво згідно накладних №T-F1, №T-F2, у т.ч. ПДВ 20% 200,00 грн' END) THEN
        RAISE EXCEPTION 'FAIL: fn_payment_split, BeerF первая поставка: %', row_to_json(p);
      END IF;
      SELECT * INTO p FROM fn_payment_split(current_date + 6)
       WHERE supplier_id = s_f AND delivery_date = current_date - 4;
      IF p.invoices <> 2 OR p.amount <> (CASE WHEN f_ret IS NULL THEN 420 ELSE 400 END)
         OR p.purpose NOT LIKE (CASE WHEN f_ret IS NULL THEN '%№T-F3 від%№T-F4 від%'
                                    WHEN EXISTS (SELECT 1 FROM schema_migrations WHERE version = '013_returns_same_day')
                                    THEN 'Оплата за пиво згідно накладних №T-F3, №T-F4 (за вирахуванням повернення №T-FR на 20,00 грн), у т.ч.%'
                                    ELSE 'Оплата за пиво згідно накладних №T-F3, №T-F4, у т.ч.%' END) THEN
        RAISE EXCEPTION 'FAIL: fn_payment_split, BeerF вторая поставка: %', row_to_json(p);
      END IF;
      IF f_ret IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM fn_payment_split_lines(current_date + 6)
                        WHERE number = 'T-F4' AND returns_deducted = 20 AND pay_amount = 100
                          AND return_ids = ARRAY[f_ret] AND NOT partial) THEN
          RAISE EXCEPTION 'FAIL: fn_payment_split_lines, возврат не вычтен из ближайшей накладной';
        END IF;
        -- после привязки возврата (как при записи платежа) сумма та же
        UPDATE invoices SET applied_to_invoice_id = (SELECT id FROM invoices WHERE supplier_id = s_f AND number = 'T-F4')
         WHERE id = f_ret;
        SELECT * INTO p FROM fn_payment_split(current_date + 6)
         WHERE supplier_id = s_f AND delivery_date = current_date - 4;
        IF p.amount <> 400 OR p.returns_deducted <> 0 THEN
          RAISE EXCEPTION 'FAIL: fn_payment_split после привязки возврата: %', row_to_json(p);
        END IF;
      END IF;

      -- долг меньше накладных (платёж без номера 300): новые оплачиваются
      -- целиком, самая старая — частично
      INSERT INTO suppliers (name, short_name, delay_days, vat_payer, iban, goods_group)
      VALUES ('T-ТЕСТ Хліб', 'T-Хліб', 2, false, 'UA000000000000000000000000002', 'хліб') RETURNING id INTO s_h;
      INSERT INTO invoices (supplier_id, invoice_date, number, shop, total)
      VALUES (s_h, current_date - 10, 'T-H1', 'м1', 1000) RETURNING id INTO h1;
      INSERT INTO invoices (supplier_id, invoice_date, number, shop, total)
      VALUES (s_h, current_date - 3, 'T-H2', 'м1', 500);
      INSERT INTO payments (payment_date, supplier_id, invoice_id, amount, method)
      VALUES (current_date - 2, s_h, NULL, 300, 'Приват24');
      SELECT * INTO p FROM fn_payment_split(current_date + 6)
       WHERE supplier_id = s_h AND delivery_date = current_date - 10;
      IF p.amount <> 700 OR p.vat IS NOT NULL
         OR p.purpose NOT IN ('Оплата за хліб часткова оплата накладної №T-H1 від ' || to_char(current_date - 10, 'DD.MM.YYYY') || ', без ПДВ',
                              'Оплата за хліб часткова оплата накладної №T-H1, без ПДВ') THEN
        RAISE EXCEPTION 'FAIL: fn_payment_split, частичная: %', row_to_json(p);
      END IF;
      IF (SELECT amount FROM fn_payment_split(current_date + 6)
           WHERE supplier_id = s_h AND delivery_date = current_date - 3) <> 500 THEN
        RAISE EXCEPTION 'FAIL: fn_payment_split, новая накладная должна оплачиваться целиком';
      END IF;

      -- ИТОГО разбивки = to_pay_new проверки; число платёжек = строк
      SELECT * INTO t FROM fn_payment_split(current_date + 6) WHERE row_type = 'ИТОГО';
      SELECT to_pay_new INTO a FROM fn_payment_audit(current_date + 6) WHERE row_type = 'ИТОГО';
      IF t.amount > a OR a - t.amount > coalesce(to_jsonb(t)->>'returns_deducted', '0')::numeric
         OR t.pay_no <> (SELECT count(*) FROM fn_payment_split(current_date + 6) WHERE row_type = 'платёжка')
         OR t.amount <> (SELECT sum(amount) FROM fn_payment_split(current_date + 6) WHERE row_type = 'платёжка') THEN
        RAISE EXCEPTION 'FAIL: ИТОГО fn_payment_split: %', row_to_json(t);
      END IF;
    END;
  END IF;

  -- 11d. Срок оплаты от даты прихода (миграция 010): накладная от сегодня−10,
  --      пришла сегодня−3, отсрочка 6 → срок сегодня+3, не просрочена;
  --      без даты прихода — от даты накладной (сегодня−8 → просрочена).
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '010_due_from_received') THEN
    DECLARE s_d int; r record;
    BEGIN
      INSERT INTO suppliers (name, short_name, delay_days, vat_payer)
      VALUES ('T-ТЕСТ Срок', 'T-Срок', 6, true) RETURNING id INTO s_d;
      INSERT INTO invoices (supplier_id, invoice_date, received_date, number, shop, total)
      VALUES (s_d, current_date - 10, current_date - 3, 'T-D1', 'м1', 100),
             (s_d, current_date - 8,  NULL,             'T-D2', 'м2', 100);
      SELECT string_agg(number || '=' || (due_date - current_date) || ':' || status, ',' ORDER BY number) AS v
        INTO r FROM v_invoices WHERE supplier_id = s_d;
      IF r.v <> 'T-D1=3:к оплате,T-D2=-2:ПРОСРОЧЕНА' THEN
        RAISE EXCEPTION 'FAIL: срок от даты прихода (010): %', r.v;
      END IF;
    END;
  END IF;

  -- 11e. Фиксированная сумма одной платёжкой (миграция 011): долг 23 730
  --      (накладные 53 730 − платёж без номера 30 000), порог и сумма 20 000
  --      → одна платёжка 20 000 «часткове погашення»; долг ровно 3 000 при
  --      сумме 3 000 → 3 000 «погашення»; долг 2 999 → не платим.
  IF EXISTS (SELECT 1 FROM schema_migrations WHERE version = '011_pay_fixed') THEN
    DECLARE s_x int; s_y int; s_z int; p record; a record; n int;
    BEGIN
      INSERT INTO suppliers (name, short_name, pay_threshold, pay_fixed_amount, vat_payer, iban, goods_group)
      VALUES ('T-ТЕСТ BakeryB', 'T-BakeryB', 20000, 20000, true, 'UA000000000000000000000000011', 'хлібобулочні вироби')
      RETURNING id INTO s_x;
      INSERT INTO invoices (supplier_id, invoice_date, received_date, number, shop, total)
      VALUES (s_x, current_date - 12, NULL,             'T-X1', 'м1', 20000),
             (s_x, current_date - 7,  current_date - 6, 'T-X2', 'м2', 20000),
             (s_x, current_date - 2,  NULL,             'T-X3', 'м1', 13730);
      INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, doc_type)
      VALUES (s_x, current_date - 3, 'T-XR', 'м1', 500, 'возврат');
      INSERT INTO payments (payment_date, supplier_id, amount, method)
      VALUES (current_date - 5, s_x, 29500, 'Приват24');
      SELECT count(*) INTO n FROM fn_payment_split(current_date + 6) WHERE supplier_id = s_x;
      IF n <> 1 THEN RAISE EXCEPTION 'FAIL: фиксированная сумма (011): платёжек % вместо 1', n; END IF;
      SELECT * INTO p FROM fn_payment_split(current_date + 6) WHERE supplier_id = s_x;
      IF p.amount <> 20000 OR p.returns_deducted <> 0 OR p.vat <> 3333.33
         OR p.purpose <> 'Оплата за хлібобулочні вироби часткове погашення заборгованості, у т.ч. ПДВ 20% 3333,33 грн'
         OR p.note NOT LIKE 'Фиксированная сумма одной платёжкой%' THEN
        RAISE EXCEPTION 'FAIL: фиксированная сумма (011): %', row_to_json(p);
      END IF;
      SELECT * INTO a FROM fn_payment_audit(current_date + 6) WHERE supplier_id = s_x;
      IF a.to_pay <> 20000 OR a.to_pay_new <> 20000 OR a.check_status <> 'OK'
         OR a.explanation NOT LIKE 'Фиксированная сумма одной платёжкой: платить 20000.00 из долга 23730.00, остаток 3730.00%' THEN
        RAISE EXCEPTION 'FAIL: фиксированная сумма, проверка (011): %', row_to_json(a);
      END IF;
      -- черновик одной строкой без накладной → уже в платёжке, новой нет
      INSERT INTO payments (payment_date, supplier_id, amount, method, status, nd)
      VALUES (current_date + 6, s_x, 20000, 'Приват24', 'черновик', 'T-9950');
      SELECT * INTO a FROM fn_payment_audit(current_date + 6) WHERE supplier_id = s_x;
      IF a.check_status <> 'УЖЕ В ПЛАТЁЖКЕ' OR a.to_pay_new <> 0 THEN
        RAISE EXCEPTION 'FAIL: фиксированная сумма, черновик (011): %', row_to_json(a);
      END IF;
      IF EXISTS (SELECT 1 FROM fn_payment_split(current_date + 6) WHERE supplier_id = s_x) THEN
        RAISE EXCEPTION 'FAIL: фиксированная сумма, черновик повторно в платёжках (011)';
      END IF;

      INSERT INTO suppliers (name, short_name, pay_threshold, pay_fixed_amount, vat_payer, iban, goods_group)
      VALUES ('T-ТЕСТ Dairy', 'T-Dairy', 3000, 3000, true, 'UA000000000000000000000000012', 'молочна продукція'),
             ('T-ТЕСТ Dairy2', 'T-Dairy2', 3000, 3000, true, 'UA000000000000000000000000013', 'молочна продукція');
      s_y := (SELECT id FROM suppliers WHERE short_name = 'T-Dairy');
      s_z := (SELECT id FROM suppliers WHERE short_name = 'T-Dairy2');
      INSERT INTO invoices (supplier_id, invoice_date, number, shop, total)
      VALUES (s_y, current_date - 2, 'T-Y1', 'м1', 1000), (s_y, current_date - 1, 'T-Y2', 'м2', 2000),
             (s_z, current_date - 1, 'T-Z1', 'м1', 2999);
      SELECT * INTO p FROM fn_payment_split(current_date + 6) WHERE supplier_id = s_y;
      IF p.amount <> 3000 OR p.invoices <> 2
         OR p.purpose <> 'Оплата за молочна продукція погашення заборгованості, у т.ч. ПДВ 20% 500,00 грн' THEN
        RAISE EXCEPTION 'FAIL: фиксированная сумма = долг (011): %', row_to_json(p);
      END IF;
      IF EXISTS (SELECT 1 FROM v_to_pay(current_date + 6) WHERE supplier_id = s_z) THEN
        RAISE EXCEPTION 'FAIL: фиксированная сумма, долг меньше порога попал в список (011)';
      END IF;
      -- итог разбивки сходится с проверкой
      IF EXISTS (SELECT 1 FROM fn_payment_split(current_date + 6) WHERE row_type = 'ИТОГО' AND check_status <> 'OK'
                   AND note LIKE '%НЕ сходится%') THEN
        RAISE EXCEPTION 'FAIL: фиксированная сумма, ИТОГО разбивки не сходится с проверкой (011)';
      END IF;
    END;
  END IF;

  -- 12. Правка по слову заказчика пишется в change_log с причиной
  PERFORM set_config('app.change_note', 'тест: исправлена сумма', true);
  UPDATE invoices SET total = 450 WHERE id = (SELECT id FROM t_ids WHERE k = 'n1');
  SELECT * INTO r FROM change_log ORDER BY id DESC LIMIT 1;
  IF r.action <> 'UPDATE' OR r.table_name <> 'invoices' OR (r.old_data->>'total')::numeric <> 400
     OR (r.new_data->>'total')::numeric <> 450 OR r.note <> 'тест: исправлена сумма' THEN
    RAISE EXCEPTION 'FAIL: change_log UPDATE %', row_to_json(r);
  END IF;

  -- 13. Аннулирование: запись VOID, накладная пропадает из расчётов
  UPDATE invoices SET voided_at = now() WHERE id = (SELECT id FROM t_ids WHERE k = 'n1');
  SELECT action INTO r FROM change_log ORDER BY id DESC LIMIT 1;
  IF r.action <> 'VOID' THEN RAISE EXCEPTION 'FAIL: VOID не записан'; END IF;
  IF EXISTS (SELECT 1 FROM v_invoices WHERE number = 'T-N1') THEN
    RAISE EXCEPTION 'FAIL: аннулированная накладная видна';
  END IF;
  IF (SELECT debt FROM v_supplier_balance WHERE supplier_id = s_nal) <> 0 THEN
    RAISE EXCEPTION 'FAIL: аннулированная накладная в долге';
  END IF;
  -- после отмены тот же номер можно внести заново, но второй раз — снова дубль
  INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, vat)
  VALUES (s_nal, current_date, 'T-N1', 'м1', 450, 0);
  BEGIN
    INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, vat)
    VALUES (s_nal, current_date, 'T-N1', 'м1', 450, 0);
    RAISE EXCEPTION 'FAIL: дубль после повторного ввода не заблокирован';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;


  -- 13a. Правила (миграция 002): новое правило видно в v_rules, правка пишется
  --      в журнал, выключенное пропадает; неверная область и дубль не принимаются
  IF NOT EXISTS (SELECT 1 FROM rules WHERE locked) THEN
    RAISE EXCEPTION 'Нет правил: запустите db/migrations/002_rules.sql и db/seed/002_rules_seed.sql';
  END IF;
  INSERT INTO rules (scope, category, title, body, author)
  VALUES ('общее', 'тест', 'T-правило', 'текст 1', 'тест') RETURNING id INTO n;
  INSERT INTO t_ids VALUES ('rule', n);
  INSERT INTO rules (scope, supplier_id, category, title, body)
  VALUES ('поставщик', s_un, 'тест', 'T-правило', 'у поставщика');   -- тот же заголовок, другая область — можно
  IF (SELECT count(*) FROM v_rules WHERE title = 'T-правило') <> 2
     OR NOT EXISTS (SELECT 1 FROM v_rules WHERE title = 'T-правило' AND supplier = 'T-Supplier U') THEN
    RAISE EXCEPTION 'FAIL: v_rules не показывает новые правила';
  END IF;
  PERFORM set_config('app.change_note', 'тест: правило уточнено', true);
  UPDATE rules SET body = 'текст 2' WHERE id = n;
  SELECT * INTO r FROM change_log ORDER BY id DESC LIMIT 1;
  IF r.table_name <> 'rules' OR r.row_id <> n OR r.old_data->>'body' <> 'текст 1'
     OR r.new_data->>'body' <> 'текст 2' OR r.note <> 'тест: правило уточнено' THEN
    RAISE EXCEPTION 'FAIL: change_log для rules %', row_to_json(r);
  END IF;
  BEGIN
    INSERT INTO rules (scope, category, title, body) VALUES ('общее', 'тест', ' t-ПРАВИЛО ', 'дубль');
    RAISE EXCEPTION 'FAIL: дубль активного правила не заблокирован';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  BEGIN
    INSERT INTO rules (scope, category, title, body) VALUES ('поставщик', 'тест', 'T-без поставщика', 'x');
    RAISE EXCEPTION 'FAIL: правило поставщика без supplier_id принято';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE rules SET active = false WHERE id = n;
  IF EXISTS (SELECT 1 FROM v_rules WHERE id = n) THEN
    RAISE EXCEPTION 'FAIL: выключенное правило видно в v_rules';
  END IF;
  INSERT INTO rules (scope, category, title, body) VALUES ('общее', 'тест', 'T-правило', 'новая редакция');  -- после выключения — можно

  -- 14. Права claude_rw: нет DELETE, TRUNCATE, DROP, правки журнала и защищённых правил
  IF current_user = 'claude_rw' THEN
    BEGIN DELETE FROM invoices WHERE number = 'T-U1';
          RAISE EXCEPTION 'FAIL: DELETE разрешён';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN TRUNCATE payments;
          RAISE EXCEPTION 'FAIL: TRUNCATE разрешён';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN DROP TABLE settings;
          RAISE EXCEPTION 'FAIL: DROP разрешён';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN UPDATE change_log SET note = 'x';
          RAISE EXCEPTION 'FAIL: правка change_log разрешена';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN INSERT INTO change_log (note) VALUES ('x');
          RAISE EXCEPTION 'FAIL: запись в change_log напрямую разрешена';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN PERFORM fn_purge_voided(ARRAY[1]);
          RAISE EXCEPTION 'FAIL: claude_rw может запускать удаление';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN DELETE FROM rules WHERE id = (SELECT id FROM t_ids WHERE k = 'rule');
          RAISE EXCEPTION 'FAIL: DELETE правила разрешён';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN UPDATE rules SET locked = false WHERE locked;
          RAISE EXCEPTION 'FAIL: claude_rw снимает защиту правила';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN INSERT INTO rules (scope, category, title, body, locked) VALUES ('общее', 'тест', 'T-lock', 'x', true);
          RAISE EXCEPTION 'FAIL: claude_rw ставит защиту правила';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
    BEGIN UPDATE rules SET body = body || ' x' WHERE id = (SELECT min(id) FROM rules WHERE locked);
          RAISE EXCEPTION 'FAIL: claude_rw правит защищённое правило';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
    END;
    BEGIN UPDATE rules SET active = false WHERE id = (SELECT min(id) FROM rules WHERE locked);
          RAISE EXCEPTION 'FAIL: claude_rw выключает защищённое правило';
    EXCEPTION WHEN raise_exception THEN
      IF SQLERRM LIKE 'FAIL:%' THEN RAISE; END IF;
    END;
    BEGIN CREATE TABLE public.t_x (id int);
          RAISE EXCEPTION 'FAIL: CREATE в схеме public разрешён';
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  ELSE
    -- под admin: удаление отменённой накладной из подтверждённого списка
    UPDATE invoices SET voided_at = now() - interval '31 days' WHERE number = 'T-N1' AND voided_at IS NOT NULL;
    IF NOT EXISTS (SELECT 1 FROM v_voided_old WHERE number = 'T-N1') THEN
      RAISE EXCEPTION 'FAIL: v_voided_old';
    END IF;
    n := fn_purge_voided(ARRAY(SELECT id FROM v_voided_old WHERE number = 'T-N1'));
    n := n + fn_purge_voided(ARRAY[(SELECT id FROM t_ids WHERE k = 'u1')]);  -- u1 не отменена: не удаляется
    IF n <> 1 OR NOT EXISTS (SELECT 1 FROM change_log WHERE action = 'DELETE' AND note LIKE 'удаление отменённой%') THEN
      RAISE EXCEPTION 'FAIL: fn_purge_voided';
    END IF;
    -- под admin защищённое правило меняется (журнал пишется)
    UPDATE rules SET body = body || ' (тест)' WHERE id = (SELECT min(id) FROM rules WHERE locked);
    IF NOT EXISTS (SELECT 1 FROM change_log WHERE table_name = 'rules' AND new_data->>'body' LIKE '%(тест)') THEN
      RAISE EXCEPTION 'FAIL: admin не может править защищённое правило';
    END IF;
    RAISE NOTICE 'Проверка прав пропущена: запустите тест под claude_rw (сейчас %)', current_user;
  END IF;

  RAISE NOTICE 'ВСЕ ПРОВЕРКИ ПРОЙДЕНЫ';
END $$;

ROLLBACK;
