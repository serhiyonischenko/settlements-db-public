# settlements-db — AI-driven supplier settlements on PostgreSQL + MCP

A system I built and run in production for two grocery stores in Ukraine: **Claude works with a PostgreSQL database through MCP** to enter supplier invoices from photos, check them, track debts of ~55 suppliers, and prepare bank payments, accounting-software files and tax invoices.

> This is the **anonymized public copy**. All suppliers, tax IDs, IBANs and amounts in `db/seed/` are fictional. The production repository is private. Domain terms (Privat24 = a Ukrainian business bank client, 1C = accounting software, M.E.Doc = e-reporting software, PRRO = cash register) are kept as they are in the real system.

## Business result (production)

| Before | After |
|---|---|
| One employee entering invoices and reconciling suppliers | Position no longer needed |
| Supplier settlements: hours every day | **−3 hours per day** |
| Tax invoices prepared by hand | **−6 working days per month** |
| Errors found late or never | Wrong VAT rate, wrong units, wrong product codes (UKTZED) are caught at entry |

~250 supplier invoices a week are entered from photos.

## How it works

```mermaid
flowchart LR
  A[Invoice photo] --> B[Claude]
  B -- MCP, role claude_rw --> C[(PostgreSQL)]
  C --> K[Entry check<br/>fn_check]
  K --> D[Payment audit<br/>fn_payment_audit]
  D --> E[Payment split<br/>fn_payment_split]
  E -- via MCP --> F[Payment orders<br/>Privat24]
  F -- paid payments return via MCP --> C
  E --> G[Invoices and payment documents<br/>for accounting software]
  E --> L[Control sheet<br/>for manual reconciliation]
  H[Cash register sales] --> I[Tax invoices<br/>M.E.Doc]
  C -- MCP read-only, role owner_ro --> J[Owner's Claude:<br/>questions & analytics]
```

**The AI enters the data; code does the math and the checks; a person signs.**

1. Claude reads an invoice photo and writes it with its own least-privilege role. It does not calculate anything.
2. **`fn_check`** (production only, not in this public copy) looks for the AI's entry mistakes: duplicates, wrong sums, a missed "do not pay" flag, unlinked returns.
3. SQL views and functions compute balances, due dates and what must be paid today.
4. **`fn_payment_audit`**, the supervisor, runs before every payment run. It reconciles invoices due with each supplier's debt, prints a total and a per-supplier breakdown with a status, and flags mismatches (returns, overpayments, payments without an invoice). It does not block payments, but the list is not approved until a mismatch is explained. Every number comes from SQL, not from the model.
5. **`fn_payment_split`** builds one payment per supplier per delivery date, with invoice numbers and VAT in the payment purpose.
6. Code then generates every output file:
   - payment orders for Privat24 (sent through MCP), which the owner signs;
   - invoices and payment documents for the accounting software;
   - a control sheet for the person who reconciles the data with the accounting system;
   - daily tax invoices for M.E.Doc, built from cash-register sales.

   These outputs are not connected to each other: they are linked only through the database and MCP.
7. Paid payments come back from Privat24 through MCP and are recorded in the database (`bank_tx_id` is unique, so a payment cannot be loaded twice).
8. The owner can ask questions through a **read-only MCP server** (`owner_mcp/`, FastMCP + Google OAuth + e-mail whitelist).

## Engineering highlights

- **Business logic in the database:** 13 schema migrations, views (`v_invoices`, `v_to_pay`, `v_supplier_balance`) and PL/pgSQL functions. See [`db/schema.sql`](db/schema.sql).
- **FIFO payment allocation:** payments without an invoice reference cover the oldest invoices first ([`012_to_pay_fifo.sql`](db/migrations/012_to_pay_fifo.sql)); returns are netted against invoices of the same delivery day first, otherwise the next unpaid one ([`008_split_returns.sql`](db/migrations/008_split_returns.sql), [`013_returns_same_day.sql`](db/migrations/013_returns_same_day.sql)).
- **Rules as data:** the AI's working rules live in the `rules` table (scope: general / supplier / store). Rules are switched off, never deleted; security rules are `locked` and editable only by the admin role. Behaviour changes without a code deploy.
- **Security by design:**
  - three DB roles: `claude_rw` (read/write, **no DELETE/TRUNCATE/DROP**), `viewer_ro`, `owner_ro` (read-only);
  - nothing is deleted: documents are cancelled with `voided_at`, and every change is written to `change_log` by a trigger;
  - secrets only in `.env` (see [`.env.example`](.env.example)); rate limiting and an e-mail whitelist on the owner MCP server;
  - daily `pg_dump` backups with retention and a monthly automated restore test ([`backup/`](backup/));
  - `main` branch protected: changes via pull request only.
- **Tests:** [`tests/smoke_test.sql`](tests/smoke_test.sql) runs inside a transaction on its own test data and rolls back; acceptance tests for individual migrations; Python tests for the MCP server.

## Try the demo

Requires PostgreSQL (tested on 16 and 18) and `psql`.

```bash
createdb settlements
for f in db/migrations/*.sql; do psql -d settlements -v ON_ERROR_STOP=1 -f "$f"; done
psql -d settlements -f db/seed/001_demo_seed.sql      # fictional suppliers, invoices, payments

psql -d settlements -c "SELECT * FROM v_supplier_balance"          # debts and overdue per supplier
psql -d settlements -c "SELECT * FROM v_to_pay(current_date)"      # what to pay today and why
psql -d settlements -c "SELECT * FROM fn_payment_split(current_date)"  # one payment per supplier+delivery date
psql -d settlements -f tests/smoke_test.sql                        # ends with a notice that all checks passed
```

Migrations create the roles' privileges; create roles `admin`, `claude_rw` and `viewer_ro` first (see `db/roles/viewer_ro.sql`). Some column values, rule texts and payment-purpose strings are in Ukrainian/Russian because the production system works in them.

Example output on the demo data:

```
 supplier           | debt     | overdue  | pay_flag
 Demo Dairy LLC     |  5630.50 |        0 |
 Demo Bakery LLC    |  5900.00 |        0 | ПЛАТИТЬ   (debt reached the 5000 threshold)
 Demo Beverages LLC | 19050.00 | 14250.00 |           (invoice V-3001 overdue)
 Demo Meat LLC      | 19600.00 |        0 | ПЛАТИТЬ   (fixed payment of 3000)
 TOTAL DEBT         | 52480.50 | 16550.00 |
```

## Repository layout

| Path | What it is |
|---|---|
| `db/migrations/` | Schema migrations 001–013 (tables, views, functions, privileges) |
| `db/schema.sql` | Full schema as the result of all migrations |
| `db/seed/001_demo_seed.sql` | Fictional demo data and sample rules |
| `owner_mcp/` | Read-only MCP server for the store owner (FastMCP, Google OAuth) |
| `tests/` | SQL smoke and acceptance tests |
| `backup/` | Backup, scheduled task registration, restore test (PowerShell) |

## About

Built by [Serhiy Onischenko](https://github.com/serhiyonischenko) — Junior Data Analyst with 13 years of running a retail business. The system was designed together with Claude: requirements → migrations → tests → pull requests.
