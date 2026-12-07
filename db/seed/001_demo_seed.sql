-- Demo data. Every name, IBAN, tax ID and amount below is fictional.
-- Dates are relative to current_date so the demo always looks "live".
-- Run as admin after all migrations:  psql -U admin -d settlements -f db/seed/001_demo_seed.sql
\set ON_ERROR_STOP on
SET client_encoding = 'UTF8';
BEGIN;

INSERT INTO settings (key, value) VALUES
  ('payer_iban', 'UA000000000000000000000000099'),
  ('privat_last_nd', '1000')
ON CONFLICT (key) DO NOTHING;

INSERT INTO suppliers (name, name_1c, short_name, edrpou, iban, delay_days, pay_threshold, vat_payer, goods_group, pay_fixed_amount) VALUES
  ('Demo Dairy LLC',        'Demo Dairy LLC',        'Dairy',   '10000001', 'UA000000000000000000000000101', 7,    NULL,  true,  'dairy',    NULL),
  ('Demo Bakery LLC',       'Demo Bakery LLC',       'Bakery',  '10000002', 'UA000000000000000000000000102', NULL, 5000,  true,  'bakery',   NULL),
  ('Demo Beverages LLC',    'Demo Beverages LLC',    'Bev',     '10000003', 'UA000000000000000000000000103', 3,    NULL,  true,  'beverages',NULL),
  ('Demo Sole Trader Ivanov','Demo Sole Trader Ivanov','Ivanov','1000000004','UA000000000000000000000000104', 6,    NULL,  false, 'snacks',   NULL),
  ('Demo Meat LLC',         'Demo Meat LLC',         'Meat',    '10000005', 'UA000000000000000000000000105', NULL, 3000,  true,  'meat',     3000);

-- Invoices (shop 'м1' / 'м2' = store 1 / store 2)
INSERT INTO invoices (supplier_id, invoice_date, number, shop, total, vat, doc_type, pay_type, received_date)
SELECT s.id, current_date - d.ago, d.num, d.shop, d.total, round(d.total*20/120, 2), d.typ, 'долг', current_date - d.ago
FROM (VALUES
  ('Demo Dairy LLC',     12, 'D-1001', 'м1', 8400.00,  'приход'),
  ('Demo Dairy LLC',      5, 'D-1002', 'м2', 6150.50,  'приход'),
  ('Demo Dairy LLC',      4, 'DR-9',   'м2',  520.00,  'возврат'),
  ('Demo Bakery LLC',     6, 'B-2001', 'м1', 3100.00,  'приход'),
  ('Demo Bakery LLC',     3, 'B-2002', 'м1', 2800.00,  'приход'),
  ('Demo Beverages LLC', 10, 'V-3001', 'м2', 14250.00, 'приход'),
  ('Demo Beverages LLC',  2, 'V-3002', 'м1', 9800.00,  'приход'),
  ('Demo Sole Trader Ivanov', 8, 'I-4001', 'м1', 2300.00, 'приход'),
  ('Demo Meat LLC',       9, 'M-5001', 'м1', 12000.00, 'приход'),
  ('Demo Meat LLC',       1, 'M-5002', 'м2', 7600.00,  'приход')
) AS d(sup, ago, num, shop, total, typ)
JOIN suppliers s ON s.name = d.sup;

-- Payments: one tied to an invoice, one "on account" (no invoice) that FIFO logic must apply
INSERT INTO payments (payment_date, supplier_id, invoice_id, amount, method, status, source)
SELECT current_date - 7, s.id, i.id, 8400.00, 'Приват24', 'проведён', 'вручную'
FROM suppliers s JOIN invoices i ON i.supplier_id = s.id AND i.number = 'D-1001' WHERE s.name = 'Demo Dairy LLC';
INSERT INTO payments (payment_date, supplier_id, invoice_id, amount, method, status, source)
SELECT current_date - 5, s.id, NULL, 5000.00, 'Приват24', 'проведён', 'вручную'
FROM suppliers s WHERE s.name = 'Demo Beverages LLC';

-- Sample rules for the AI (the real production set has ~100 rules; these show the mechanism)
INSERT INTO rules (scope, category, title, body, source, author, locked) VALUES
  ('общее', 'безопасность', 'No deletes',
   'Never delete data. Cancel a document by setting voided_at; every change is written to change_log.',
   'design decision', 'Owner', true),
  ('общее', 'безопасность', 'Secrets stay out of chat',
   'Never ask for or print passwords, tokens or IBAN-signing keys. Secrets live only in .env on the host.',
   'design decision', 'Owner', true),
  ('общее', 'накладные', 'Invoice entry from photo',
   'Read supplier, number, date, totals and VAT from the photo; check that line totals add up and that the number is not a duplicate before writing.',
   'owner decision', 'Owner', false),
  ('общее', 'оплата', 'Payment terms',
   'Due date = received_date (or invoice_date) + supplier.delay_days. Suppliers without terms are paid when the debt reaches pay_threshold.',
   'owner decision', 'Owner', false);

COMMIT;
