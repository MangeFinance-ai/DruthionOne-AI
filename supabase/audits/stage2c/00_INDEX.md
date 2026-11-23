# Stage 2C live audit — read-only, 18 files

**Nothing in this folder writes.** No migration, no grant change, no schema
change, no policy change, no data change. Every file is a single `SELECT` or a
`WITH … SELECT`. Verified two ways: a scan for write keywords returns nothing,
and every file runs clean against two throwaway databases.

## How to run

Supabase SQL Editor. **One file at a time, paste the whole file, run, paste the
result back.** The Editor returns only the *last* result set of a script, so
every file here ends with exactly one `SELECT` — that constraint is why this is
eighteen files instead of one.

No `psql` meta-commands anywhere, so nothing here depends on a terminal.

## Order matters for only three of them

Run **07**, **15** and **10** first if you want the headline answers quickly:

| First | Answers |
|---|---|
| `07_authenticated_dml_verdict` | Does `authenticated` hold INSERT/UPDATE on the settlement tables *right now*? |
| `15_row_counts` | Has anyone already used it? |
| `10_postgrest_exposure` | Is the schema reachable from a browser? |

Together those three decide whether the lockdown ships this week or with the
rest of Stage 2C. Everything else is contract input.

## The files

| # | File | Section | What it settles |
|---|---|---|---|
| 01 | `presence_and_ownership` | A | Which candidate tables exist, owner, RLS on/forced |
| 02 | `columns` | A | ⚠️ **The real column list.** Replaces every fixture guess |
| 03 | `constraints` | A | PK/FK/UNIQUE/CHECK with full definitions |
| 04 | `indexes` | A | Whether the balance aggregates have support; existing uniqueness |
| 05 | `foreign_keys` | A, G | FKs resolved to targets, with on-delete/on-update |
| 06 | `table_privileges` | B | Every grant, every grantee, read from `relacl` |
| 07 | `authenticated_dml_verdict` | B | ⚠️ **The headline.** INSERT/UPDATE/DELETE per table, DIRECT vs PUBLIC vs none |
| 08 | `rls_policies` | C | The actual 24 policies, with `USING` and `WITH CHECK` |
| 09 | `write_reachability_verdict` | C | Grant **and** policy combined — the only honest "can they write" |
| 10 | `postgrest_exposure` | D | Is `druthion_test` exposed to the Data API |
| 11 | `stray_test_objects` | D | Fixture-shaped objects that reached live (expected: none) |
| 12 | `legal_entity_boundary` | G | STORED / DERIVABLE / AMBIGUOUS / ABSENT |
| 13 | `amount_and_currency_columns` | H | ⚠️ Does `allocated_amount` exist, and at what scale |
| 14 | `status_vocabulary_in_use` | A | Status values **present** (not values *allowed* — nothing defines those) |
| 15 | `row_counts` | A | Exact counts. Zero allocations = premise holds |
| 16 | `balance_reconciliation` | A | ⚠️ **Are live invoice balances already wrong?** |
| 17 | `functions_touching_settlement` | F | Any function live that the repo does not contain |
| 18 | `triggers` | F | Anything already maintaining balances |

## Three things worth knowing before you read the results

**File 07 has a built-in control.** The four invoice tables are included
alongside the four settlement tables. Stage 2B revoked INSERT/UPDATE on the
invoice tables, so they should read `none` while the settlement tables read
`DIRECT`. If the invoice rows do **not** read `none`, Stage 2B is not applied
to that database and every other reading in the pack needs re-interpreting.
Verified on a throwaway: before a lockdown all eight read `DIRECT`; after, the
four controls flip to `none` and the settlement four do not move.

**`DIRECT` and `PUBLIC` are different findings with different fixes.** A
privilege held through a `PUBLIC` grant is inherited by every role, and
revoking it from `authenticated` does nothing at all — measured during the
Stage 2B ACL work. File 07 reports which of the two it is, because the remedy
depends on it.

**File 16 may come back saying NOT RUNNABLE, and that is a result.** It depends
on `receipt_allocation.allocated_amount`, which is named only in a fixture whose
own header calls its non-key columns placeholders. Rather than failing with a
bare "column does not exist", the file checks first and returns one row naming
exactly which objects are missing. Send that row back unchanged — it answers
section H directly.
