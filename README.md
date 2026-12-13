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
  A[Invoice photos] --> M[Claude + MCP server]
  R[Cash register sales] --> M
  M <-->|data in, files out| D[(PostgreSQL<br/>fn_check · fn_payment_audit · calculation · rules)]
  M -->|payment orders| P[Privat24]
  P -->|paid payments| M
  M -->|invoice files, payment documents| U[Accounting software]
  M -->|daily control sheet| C[Control sheet]
  M -->|tax invoices| E[M.E.Doc]
  D -. read-only MCP, role owner_ro .-> J[Owner's Claude:<br/>questions & analytics]
```

**The AI enters the data; the database does the math and the checks; the owner moves files through the MCP server and signs.** The MCP server is the hub: the database never talks to Privat24, the accounting software or M.E.Doc directly.

1. The owner photographs a supplier invoice and gives it to Claude. Claude enters the data into the database through the MCP server (role `claude_rw`, least privilege). It does not calculate anything.
2. Inside the database:
   - **`fn_check`** (production only, not in this public copy) looks for the AI's entry mistakes: duplicates, wrong sums, a missed "do not pay" flag, unlinked returns;
   - **`fn_payment_audit`**, the supervisor, runs before every payment run. It reconciles invoices due with each supplier's debt, prints a total and a per-supplier breakdown with a status, and flags mismatches (returns, overpayments, payments without an invoice). It does not block payments, but the list is not approved until a mismatch is explained;
   - SQL views and **`fn_payment_split`** compute balances, due dates and one payment per supplier per delivery date, with invoice numbers and VAT in the payment purpose.
   Every number comes from SQL, not from the model.
3. The database generates payment orders. They go to the owner through the MCP server, and the owner sends them to Privat24.
4. Paid payments from Privat24 are passed back through the MCP server and recorded in the database (`bank_tx_id` is unique, so a payment cannot be loaded twice). The database then generates payment documents for the accounting software, and the owner takes them from the MCP server.
5. On request, the database also generates invoice files from the invoice data, ready to be imported into the accounting software.
6. A daily control sheet is built from the invoices and the registered payments, for the person who reconciles the data with the accounting system.
7. Cash-register sales go to Claude, which builds the daily tax invoices for M.E.Doc using the rules stored in the database.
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
