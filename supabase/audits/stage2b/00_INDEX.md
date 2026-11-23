# Stage 2B write-contract audit — Supabase SQL Editor edition

Eighteen standalone files. **Run them one at a time and copy each result grid back.**

⚠️ **Why they are split.** The Supabase SQL Editor returns only the **last** result
set when a script contains several statements — which is why the first run came
back with the ACL section and nothing else. Every file here produces **exactly one
result set**, and none contains a psql meta-command (`\echo`, `\pset`), which the
editor cannot execute.

Read-only throughout: no file creates, changes or writes anything. Safe on live.

Audit semantics are **identical** to the single-file psql edition at
`supabase/audits/stage2b_invoice_write_contract_audit.sql`. Nothing was added to
or removed from what is being asked — only the packaging changed, plus the one
rewrite noted against file 15.

## Run order

| # | File | Answers |
|---|---|---|
| 01 | `01_columns.sql` | every column: type, nullability, **default**, **generated**, identity |
| 02 | `02_check_constraints.sql` | the **only** authoritative vocabulary for `status_code` / `approval_status` / `match_status`, and every amount/date/quantity range |
| 03 | `03_unique.sql` | unique constraints **and** unique indexes (incl. partial) — is the duplicate-number rule real, and at what scope |
| 04 | `04_foreign_keys.sql` | what each lookup column points at; delete/update rules |
| 05 | `05_triggers_on_invoice.sql` | triggers on the four invoice tables |
| 06 | `06_trigger_bodies.sql` | what those triggers actually do |
| 07 | `07_triggers_on_allocations.sql` | ⭐ **triggers on `payment_allocation` / `receipt_allocation`** — see below |
| 08 | `08_functions_referencing.sql` | does a create-invoice RPC already exist |
| 09 | `09_function_bodies.sql` | if one does, **its body is the write contract** |
| 10 | `10_rules.sql` | RULES (rare, silently rewrite writes) |
| 11 | `11_views.sql` | views over the invoice tables, and whether they are **writable** |
| 12 | `12_acls.sql` | table- and column-level ACLs — the baseline any lockdown is measured against |
| 13 | `13_tables_rls_policies.sql` | RLS state and policy counts (confirms Stage 2A is live) |
| 14 | `14_column_comments.sql` | column comments, if anyone wrote any |
| 15 | `15_status_values_present.sql` | values **present** in status columns — a lower bound, **not** a vocabulary |
| 16 | `16_document_sequence.sql` | is `document_sequence` wired to anything at all |
| 17 | `17_period_vocabulary.sql` | the accounting-period OPEN/CLOSED vocabulary |
| 18 | `18_currency_fx.sql` | functional currency, and whether any FX rate source exists |

## The three files to read first

**07 is the most important file in the audit.** If `paid_txn_amount` /
`outstanding_txn_amount` are maintained automatically, the trigger doing it almost
certainly lives on an allocation table — that is where the event happens — and
file 05 is structurally blind to it. A hit here settles the paid/outstanding
question outright: those columns are stored and maintained, and nothing else may
ever write them.

**08 and 09 can make most of the rest moot.** If a trusted create-invoice RPC
already exists, the frontend contract is "call that function", not "insert these
columns".

**03 may produce the one migration this stage is allowed.** If no unique index
protects the invoice number, that is a genuine constraint defect rather than a
design question.

## Two cautions about reading the output

⚠️ **File 15 lists values that EXIST, not values that are ALLOWED.** Only file 02
(a CHECK constraint) or a product decision establishes a vocabulary. A gate
written against a guessed value **fails open** — an unrecognised code sails
straight past `<> 'CLOSED'`.

⚠️ **An empty result is an answer, not a failure.** "No rules", "no FX rate
table", "no function reads `document_sequence`" are each findings worth recording.
Please send empty grids back too.

## Implementation note

File 15 is the only query that differs mechanically from the psql edition. That
section used a `DO` block with `RAISE NOTICE`, which returns **no result set** in
the SQL Editor. It is rewritten with `query_to_xml()`, which runs the per-column
dynamic query inside a plain `SELECT` and returns the answers as rows. Same
question, same read-only guarantee, and it probes only columns that exist — a
column absent from a table is skipped rather than erroring.
