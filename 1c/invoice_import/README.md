# 1C invoice import (XLSX → goods receipt document)

A custom extension for a 1C:Trade Management form module ("simplified goods receipt entry" data processor). It lets me turn a supplier invoice, prepared as an `.xlsx` file by the accounting database in this repository, into a 1C goods receipt document in one click — without Excel installed and without retyping headers.

> Only my own code is published here (`InvoiceImport.bsl`). The standard part of the vendor's form module is not included. Organisation, store and contract names in the code are replaced with neutral identifiers (`Магазин1`, `Магазин2`, `ДоговорПоУмолчанию`, `УправленческийУчет`); the BSL comments are in Russian.

## What it does

| Block | Purpose |
|---|---|
| Header autofill from the file name | Parses the file name and fills date, counterparty, contract, price types, warehouse, incoming number, comment |
| Counterparty matching | Looks up by tax ID first, then by normalised name (legal-form words, quotes and apostrophes ignored); asks "Is this the same supplier?" on a fuzzy match; manual pick from the directory as a fallback |
| XLSX reader without Excel | Reads `.xlsx` as a ZIP archive + XML (shared strings, sheet cells), so it works on a server or a PC without Office |
| Item matching / creation | Finds or creates goods by barcode/article, updates unit of measure and group, keeps only the needed organisations on an item |
| UKTZED codes | Normalises customs codes (`2202100000` → `2202 10 00 00`), finds or creates the classifier entry |

## File name convention

```
YYYY-MM-DD_s1|s2_<supplier name as on the invoice, no quotes>_<tax ID>_<invoice no>.xlsx
2026-01-15_s1_TOV ALFA_12345678_INV-0000001.xlsx      (fictional example)
```

- date = goods arrival date; `s1` / `s2` = store (`м1` / `м2` in the code);
- the tax ID (8–10 digits) is optional — without it the last part is the invoice number;
- quotes are not allowed in the name (a browser turns them into `_`); empty parts are dropped;
- if the name cannot be parsed, the header fields are cleared and a hint with the correct format is shown (no stale data from the previous file).

## Version history (short)

- **v25** — if the counterparty is not found or several match, choose directly from the list or the directory.
- **v24** — lookup by tax ID, then by name; header cleared on failure; double spaces and typographic quotes normalised.
- **v23** — empty file-name parts dropped, tax ID searched among parts.
- **v22** — document time = moment of creation.
- **v21** — item organisations and groups.
- **v20** — unit of measure taken from the file.
- **v19** — header autofill from the file name.

## Context

Part of the [settlements-db-public](../README.md) project: invoices are entered into PostgreSQL from photos, the database exports a ready XLSX, and this module loads it into 1C accounting.
